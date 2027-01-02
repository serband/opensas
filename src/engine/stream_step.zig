//! Native DATA step adapter. Only the two row boundaries are replaced.
//! The existing executor still compiles the schema and runs the SAS program.
const std = @import("std");
const sas = @import("sas");
const rules = @import("expression_rules.zig");
const Error = sas.diag.Error;
const Dataset = sas.dataset.Dataset;
const Pdv = sas.pdv.Pdv;
const Token = sas.lexer.Token;
const eqi = std.ascii.eqlIgnoreCase;

pub const Member = struct {
    name: []const u8,
    range: sas.io.ObservationRange,
};

const Direct = struct {
    inputs: []const Member,
    drivers: usize,
    keyed: bool,
};

pub const Source = union(enum) {
    direct: Direct,
    dataset: []const Member,
    merge: []const Member,
    update: []const Member,
    infile,
    generated,
    cards,

    pub fn independentCursors(self: Source) bool {
        return self == .merge or self == .update;
    }

    pub fn members(self: Source) []const Member {
        return switch (self) {
            .dataset, .merge, .update => |list| list,
            .direct => |d| d.inputs,
            .infile, .generated, .cards => &.{},
        };
    }
};
pub const Table = struct {
    source: sas.engine.batch.Source,
    descriptor: *Dataset,
    range: sas.io.ObservationRange = .{},
};

// Preserve IN= in the ordinary parser's descriptor. Ranges apply to
// each member independently, after its WHERE selection.
fn memberRange(tokens: []const Token, pos: *usize) ?sas.io.ObservationRange {
    var seen_in = false;
    var i = pos.* + 1;
    const start = i;
    while (i < tokens.len and tokens[i].tag != .rparen) {
        if (i + 2 >= tokens.len or tokens[i].tag != .name or tokens[i + 1].tag != .eq) return null;
        const key = tokens[i].text;
        if (eqi(key, "in")) {
            if (seen_in or tokens[i + 2].tag != .name) return null;
            seen_in = true;
            i += 3;
        } else {
            const first = eqi(key, "firstobs");
            if (!first and !eqi(key, "obs")) return null;
            const value = sas.io.parseObsValue(tokens, i + 2) orelse return null;
            if (first and value.val == 0) return null;
            i += 2 + value.consumed;
        }
    }
    if (i == start or i >= tokens.len) return null;
    pos.* = i + 1;
    return sas.io.observationRange(tokens[start..i]);
}

// Array expansion can create many PDV slots from one small declaration.
// Identify these steps before parsing so the parser shares their budget.
pub fn hasArrays(body: []const Token) bool {
    for (body, 0..) |t, i| {
        if (t.tag == .name and eqi(t.text, "array") and i + 1 < body.len and body[i + 1].tag == .name) return true;
    }
    return false;
}

/// Check spelling as well as the AST. The parser can lower unsupported
/// instructions to inert nodes, and SET options need their own read rules.
pub fn sourceOf(a: std.mem.Allocator, body: []const Token, standalone: bool) error{ OutOfMemory, SetOptions }!?Source {
    var source: ?Source = null;
    var arrays: std.ArrayList([]const u8) = .empty;
    var loop = false;
    var cards = false;
    scan: for (body, 0..) |t, i| {
        if (i > 0 and body[i - 1].tag != .semicolon) {
            if (t.tag != .name or !eqi(t.text, "set") or body[i - 1].tag != .name or
                (!eqi(body[i - 1].text, "then") and !eqi(body[i - 1].text, "else"))) continue;
        }
        if (t.tag == .semicolon or t.tag == .eof or (t.tag == .data_line and source != null and source.? == .cards)) continue;
        if (t.tag != .name) return null;
        if (i + 1 < body.len and (body[i + 1].tag == .eq or body[i + 1].tag == .plus)) continue;
        if (i + 1 < body.len and eqi(t.text, "do") and body[i + 1].tag == .name) loop = true;
        if (i + 1 < body.len and eqi(t.text, "array") and body[i + 1].tag == .name) {
            try arrays.append(a, body[i + 1].text);
            continue;
        }
        if (i + 1 < body.len and (body[i + 1].tag == .lbrace or body[i + 1].tag == .lparen)) {
            for (arrays.items) |name| if (eqi(name, t.text)) continue :scan;
        }
        if ((standalone or cards) and (eqi(t.text, "cards") or eqi(t.text, "datalines") or eqi(t.text, "lines") or
            eqi(t.text, "datalines4") or eqi(t.text, "cards4")))
        {
            if (source != null) return null;
            source = .cards;
            continue;
        }
        if (eqi(t.text, "infile")) {
            if (source != null) return null;
            source = .infile;
            continue;
        }
        if (eqi(t.text, "input")) {
            // Inline cards follow their INPUT. The AST pass requires both.
            if (source == null) {
                cards = true;
                continue;
            }
            if (source == null or source.? != .infile) return null;
            continue;
        }
        const merge = eqi(t.text, "merge");
        const update = eqi(t.text, "update");
        if (merge or update or eqi(t.text, "set")) {
            if (i + 2 >= body.len or body[i + 1].tag != .name) return null;
            var members: std.ArrayList(Member) = .empty;
            var j = i + 1;
            while (j < body.len and body[j].tag == .name) {
                if (j + 1 < body.len and body[j + 1].tag == .eq) break;
                const name = body[j].text;
                j += 1;
                const range = if (j < body.len and body[j].tag == .lparen)
                    memberRange(body, &j) orelse return error.SetOptions
                else
                    sas.io.observationRange(&.{});
                try members.append(a, .{ .name = name, .range = range });
            }
            var keyed = false;
            var point = false;
            var end = false;
            while (j < body.len and body[j].tag != .semicolon) : (j += 3) {
                if (keyed and body[j].tag == .slash and j + 1 < body.len and eqi(body[j + 1].text, "unique")) {
                    j += 2;
                    break;
                }
                if (j + 2 >= body.len or body[j + 1].tag != .eq or body[j + 2].tag != .name) return null;
                const option = body[j].text;
                if (eqi(option, "end")) {
                    end = true;
                    continue;
                }
                if (!merge and !update) {
                    if (eqi(option, "point")) {
                        point = true;
                        continue;
                    }
                    if (eqi(option, "key")) {
                        keyed = true;
                        continue;
                    }
                    if (eqi(option, "keyreset")) continue;
                }
                if (update and eqi(option, "updatemode")) continue;
                if (merge or update or !eqi(option, "nobs")) return null;
            }
            if (members.items.len == 0 or j == body.len or (update and members.items.len != 2)) return null;
            if (keyed or point) {
                if (end or (keyed and (point or members.items.len != 1))) return null;
                if (source) |prev| {
                    if (prev != .dataset) return null;
                    try members.insertSlice(a, 0, prev.dataset);
                }
                const drivers = if (source) |prev| prev.dataset.len else 0;
                source = .{ .direct = .{ .inputs = members.items, .drivers = drivers, .keyed = keyed } };
                continue;
            }
            if (source != null) return null;
            source = if (update) .{ .update = members.items } else if (merge) .{ .merge = members.items } else .{ .dataset = members.items };
            continue;
        }
        for ([_][]const u8{ "if", "else", "select", "when", "otherwise", "return", "do", "end", "leave", "continue", "by", "put", "putlog", "file", "output", "stop", "delete", "keep", "drop", "rename", "retain", "length", "label", "format", "informat", "where", "run" }) |keyword| {
            if (eqi(t.text, keyword)) break;
        } else return null;
    }
    if (cards and source == null) return null;
    return source orelse if (standalone or loop) .generated else null;
}

// Stateful queues run only inside the ordered program, never while
// looking ahead for a WHERE match or initializing a retained variable.
fn local(e: *const sas.ast.Expr, context: rules.Context) bool {
    switch (e.*) {
        .num, .str, .missing, .variable => return true,
        .array_ref => |ref| return context == .data_row and local(ref.index, context),
        .unary => |u| return local(u.operand, context),
        .binary => |b| return local(b.lhs, context) and local(b.rhs, context),
        .call => |c| {
            for (c.args) |*arg| if (!local(arg, context)) return false;
            if (context == .data_row) {
                if (eqi(c.name, "vlength") and c.args.len == 1 and c.args[0] == .variable) return true;
                // For a one-based vector the parser passes its count. Lists
                // of variables keep a reference to the frozen membership.
                if (eqi(c.name, "dim") or eqi(c.name, "lbound") or eqi(c.name, "hbound")) {
                    if (c.args.len == 0 or c.args.len > 2) return false;
                    const arg = c.args[0];
                    return arg == .num or (arg == .array_ref and arg.array_ref.special != null);
                }
                // The parser lowers dynamic multi-axis subscripts to this
                // call. The evaluator checks each axis before flattening.
                if (eqi(c.name, "__dimchk")) return sas.eval.validDimensionCheck(c);
            }
            return rules.lookup(c.name, context) != null;
        },
    }
}

fn allowed(s: sas.ast.Stmt) bool {
    var check = LoopPlan{};
    return check.check(s, false);
}

// Check loop bodies on every driver. For direct access, bind one SET at
// its statement node. A preceding sequential SET still owns iteration.
const LoopPlan = struct {
    plan: ?Direct = null,
    driver: bool = false,
    lookup: bool = false,
    loop: bool = false,

    fn check(self: *LoopPlan, s: sas.ast.Stmt, nested: bool) bool {
        switch (s) {
            .set => |names| {
                const plan = self.plan orelse return false;
                const driving = plan.drivers != 0 and !self.driver;
                if (self.lookup or (driving and nested)) return false;
                const inputs = if (driving) plan.inputs[0..plan.drivers] else plan.inputs[plan.drivers..];
                if (names.len < inputs.len) return false;
                for (inputs, names[0..inputs.len]) |m, name| {
                    if (!eqi(m.name, std.mem.sliceTo(name, '('))) return false;
                }
                var direct = false;
                for (names[inputs.len..]) |opt| {
                    if (std.mem.startsWith(u8, opt, "\x00nobs=")) continue;
                    if (driving and std.ascii.startsWithIgnoreCase(opt, "\x00end=")) continue;
                    if (!driving and plan.keyed and (std.mem.startsWith(u8, opt, "\x00keyreset=") or eqi(opt, "\x00unique=1"))) continue;
                    if (direct or !std.ascii.startsWithIgnoreCase(opt, if (plan.keyed) "\x00key=" else "\x00point=")) return false;
                    direct = true;
                }
                if (direct == driving) return false;
                if (driving) self.driver = true else self.lookup = true;
            },
            .do_ => |block| {
                switch (block.header) {
                    .simple => {},
                    .until_, .while_ => |cond| {
                        if (!local(cond, .data_row)) return false;
                        self.loop = true;
                    },
                    .iter => |it| {
                        if (!local(it.start, .data_row) or !local(it.stop, .data_row)) return false;
                        if (it.by) |by| if (!local(by, .data_row)) return false;
                        self.loop = true;
                    },
                    .list => |list| {
                        for (list.specs) |v| {
                            if (!local(v.start, .data_row)) return false;
                            if (v.stop) |e| if (!local(e, .data_row)) return false;
                            if (v.by) |e| if (!local(e, .data_row)) return false;
                        }
                        self.loop = true;
                    },
                }
                for (block.body) |stmt| if (!self.check(stmt, true)) return false;
            },
            .if_ => |f| {
                if (!local(f.cond, .data_row)) return false;
                if (f.then_branch) |b| if (!self.check(b.*, true)) return false;
                if (f.else_branch) |b| if (!self.check(b.*, true)) return false;
            },
            .array => |decl| for (decl.inits) |e| {
                if (!local(e, .retain_init)) return false;
            },
            .array_assign => |x| if (!local(x.array.index, .data_row) or !local(x.value, .data_row)) return false,
            .assign => |x| if (!local(x.value, .data_row)) return false,
            .put => |items| for (items) |item| switch (item) {
                .hold => return false,
                .array_elem => |ae| if (ae.index) |ix| {
                    if (!local(ix, .data_row)) return false;
                },
                .col_expr => |e| if (!local(e, .data_row)) return false,
                else => {},
            },
            .output, .return_, .select_nomatch, .delete, .null_stmt, .stop, .leave, .continue_ => {},
            .retain => |items| for (items) |item| {
                if (item.init) |v| if (!local(v, .retain_init)) return false;
            },
            .file => |f| if (!f.print_log) return false,
            .length_pos, .drop, .keep, .rename, .format, .informat => {},
            else => return false,
        }
        return true;
    }
};

pub fn supported(program: sas.ast.Program, source: Source) bool {
    if (source == .direct or source == .generated) {
        var check = LoopPlan{ .plan = if (source == .direct) source.direct else null };
        for (program) |s| if (!check.check(s, false)) return false;
        if (source == .generated) return true;
        if (!check.lookup) return false;
        return check.driver or !check.loop or program[program.len - 1] == .stop;
    }
    var file = source == .cards;
    var seen = false;
    var held = false;
    var by = false;
    const members = source.members();
    for (program) |s| switch (s) {
        inline .set, .merge, .update => |names, tag| {
            if (seen or members.len == 0 or names.len < members.len) return false;
            if ((tag == .merge) != (source == .merge) or (tag == .update) != (source == .update)) return false;
            for (members, 0..) |m, i| {
                const base = std.mem.sliceTo(names[i], '(');
                if (!eqi(m.name, base)) return false;
            }
            for (names[members.len..]) |opt| {
                if (std.ascii.startsWithIgnoreCase(opt, "\x00end=")) continue;
                if (tag == .update and eqi(opt, "\x00updatemode=nomissingcheck")) continue;
                if (tag != .set or !std.mem.startsWith(u8, opt, "\x00nobs=")) return false;
            }
            seen = true;
        },
        .infile => |inf| {
            if (source != .infile or file or inf.inline_data) return false;
            // PAD uses the shared fixed-width reader and a virtual LRECL.
            // Delimited input has a separate cursor and short-field rules.
            if (inf.pad and (inf.dsd or inf.dlm != null or inf.linesize != null)) return false;
            file = true;
        },
        .datalines => if (source != .cards) return false,
        .input => |items| {
            // Consecutive top-level reads can resume a held record.
            // Independent or conditional drivers need a separate plan.
            if (!file or (seen and !held)) return false;
            held = false;
            for (items, 0..) |it, i| {
                if (it.col_expr) |expr| {
                    if (!local(expr, .data_where)) return false;
                } else if (it.arr_index) |ix| {
                    if (it.arr_elements.len == 0 or !local(ix, .data_where)) return false;
                } else if (it.name.len == 0) {
                    const inf = it.informat orelse return false;
                    if (inf.len == 0) return false;
                    if (eqi(inf, "@") or eqi(inf, "@@")) {
                        if (i + 1 != items.len) return false;
                        held = true;
                    } else if (inf[0] != '/' and inf[0] != '#' and inf[0] != '@' and inf[0] != '+') return false;
                }
            }
            seen = true;
        },
        .file => |f| if (!f.print_log) return false,
        .where_ => |e| if (source == .infile or source == .cards or !local(e, .data_where)) return false,
        // Multiple sorted inputs with BY require interleaving, not concatenation.
        .by => |keys| {
            if (by or keys.len == 0 or source == .infile or source == .cards or (source == .dataset and members.len != 1)) return false;
            by = true;
        },
        .retain => |items| for (items) |item| {
            if (item.init) |v| if (!local(v, .retain_init)) return false;
        },
        .length_pos, .drop, .keep, .rename, .format, .informat, .null_stmt => {},
        // A prefix can inspect NOBS= or the preceding iteration. It may
        // not bypass the read or produce rows before the driver advances.
        .if_ => |f| {
            // A STOP guard may precede INPUT. A bare INPUT after a hold
            // releases that line without requesting another field.
            const yes = f.then_branch;
            if (held and yes != null and yes.?.* == .input and yes.?.input.len == 0 and f.else_branch == null) {
                if (!local(f.cond, .data_row)) return false;
                held = false;
            } else {
                if (!seen and (source != .infile or yes == null or yes.?.* != .stop or f.else_branch != null)) return false;
                if (!allowed(s)) return false;
            }
        },
        .array => if (!allowed(s)) return false,
        .assign, .array_assign, .put => if ((!seen and source == .infile) or !allowed(s)) return false,
        else => if (!seen or !allowed(s)) return false,
    };
    // MERGE advances one row per live input without BY. With BY the
    // same driver advances only the inputs matching the current key.
    return seen;
}

const batch = sas.engine.batch;
pub const Result = struct {
    rows_in: usize,
    rows_out: usize,
    batches: usize,
    selected: usize,
    probes: usize,
    hits: usize,
    index_bytes: u64,
};

// A RETAIN, an earlier branch or a character LAG can leave a numeric
// placeholder in the compiled PDV. The interpreter can correct a guessed
// type on first assignment. A fixed-width writer cannot change its schema.
fn rowType(pdv: *const Pdv, e: *const sas.ast.Expr) ?sas.pdv.VarType {
    return switch (e.*) {
        .num, .missing, .unary => .num,
        .str => .char,
        .binary => |b| if (b.op == .concat) .char else .num,
        .variable => |name| if (pdv.indexOf(name)) |i| pdv.vars.items[i].type else .num,
        .array_ref => |ref| blk: {
            const names = sas.eval.arrayMembers(pdv, ref) orelse break :blk null;
            if (names.len == 0) break :blk null;
            const slot = pdv.indexOf(names[0]) orelse break :blk null;
            break :blk pdv.vars.items[slot].type;
        },
        .call => |c| {
            if (eqi(c.name, "dim") or eqi(c.name, "lbound") or eqi(c.name, "hbound") or eqi(c.name, "vlength")) return .num;
            const rule = rules.lookup(c.name, .data_row) orelse return null;
            return switch (rule.result) {
                .numeric => .num,
                .character => .char,
                .like_argument => if (c.args.len > 0) rowType(pdv, &c.args[0]) else null,
            };
        },
    };
}

fn stableAssignments(pdv: *const Pdv, stmt: sas.ast.Stmt) bool {
    switch (stmt) {
        .assign => |x| {
            const v = pdv.vars.items[pdv.indexOf(x.target) orelse return false];
            if (v.guessed and rowType(pdv, x.value) != v.type) return false;
        },
        .array_assign => |x| {
            const names = sas.eval.arrayMembers(pdv, x.array) orelse return false;
            const result = rowType(pdv, x.value);
            for (names) |name| {
                const v = pdv.vars.items[pdv.indexOf(name) orelse return false];
                if (v.guessed and result != v.type) return false;
            }
        },
        .if_ => |x| {
            if (x.then_branch) |b| if (!stableAssignments(pdv, b.*)) return false;
            if (x.else_branch) |b| if (!stableAssignments(pdv, b.*)) return false;
        },
        .do_ => |block| {
            if (block.header == .list) {
                const list = block.header.list;
                const v = pdv.vars.items[pdv.indexOf(list.name) orelse return false];
                for (list.specs) |spec| {
                    const ty = if (spec.stop != null) sas.pdv.VarType.num else rowType(pdv, spec.start);
                    if (v.guessed and v.type != ty) return false;
                }
            }
            for (block.body) |child| if (!stableAssignments(pdv, child)) return false;
        },
        else => {},
    }
    return true;
}

// Concatenation reuses a single cursor. MERGE and UPDATE keep one per
// member, with a borrowed head valid until that cursor advances.
const Cursor = struct {
    scan: ?batch.Scan = null,
    input: batch.Rows = undefined,
    cells: []sas.Value = &.{},
    filter: Pdv = undefined,
    matched: usize = 0,
    rows: usize = 0,

    fn open(self: *Cursor, tx: *Transfer, t: Table) Error!void {
        self.* = .{};
        const a = tx.allocator;
        const columns = try a.alloc(usize, t.descriptor.columns.items.len);
        errdefer a.free(columns);
        for (columns, 0..) |*col, i| col.* = i;
        const schema = batch.fileSchema(a, t.source, columns) catch |e| return tx.problem(e);
        errdefer a.free(schema);
        const cells = try a.alloc(sas.Value, columns.len);
        errdefer a.free(cells);
        self.filter = Pdv.init(tx.arena);
        for (t.descriptor.columns.items, 0..) |c, i| {
            if (try self.filter.define(c.name, c.type) != i) return tx.problem(error.DuplicateColumn);
            if (c.len) |len| self.filter.vars.items[i].len = len;
        }
        if (tx.concat() and t.source == .native)
            t.source.native.setProjection(null) catch |e| return tx.problem(e);
        const p = batch.Projection{ .columns = columns, .schema = schema };
        self.scan = batch.Scan.open(tx.budget, t.source, p, .all, 1024) catch |e| {
            if (e == error.MemoryBudgetTooSmall) return tx.d.fail(error.ExecError, 0, "MEMSIZE={d} is too small for DATA step batches", .{tx.budget.limit});
            return tx.problem(e);
        };
        self.cells = cells;
        self.input = .{ .scan = &self.scan.? };
    }

    fn close(self: *Cursor, tx: *Transfer) void {
        if (self.scan) |*scan| {
            const p = scan.batch.projection;
            tx.batches += scan.batches;
            scan.batch.deinit();
            tx.allocator.free(p.columns);
            tx.allocator.free(p.schema);
        } else return;
        const source = self.scan.?.source;
        self.scan = null;
        tx.allocator.free(self.cells);
        self.cells = &.{};
        if (tx.concat() and source == .native) source.native.park();
    }
};

/// Stable for the whole step. The executor routes by descriptor identity,
/// including repeated writes to a single member in one OUTPUT list.
pub const Output = struct {
    ds: Dataset,
    options: []const Token,
    spool: sas.engine.work.Spool = .{},
    target: ?sas.engine.output.Target = null,
    writer: ?sas.engine.output.Writer = null,
    projection: ?sas.io.OutputProjection = null,
    rows: usize = 0,

    pub fn deinit(self: *Output, io: std.Io) void {
        if (self.target) |target| target.discardPending(io);
        self.spool.deinit();
    }
};

const Transfer = struct {
    io: std.Io,
    d: *sas.diag.Diagnostics,
    tables: []const Table,
    independent: bool,
    cursors: []Cursor,
    finished: usize = 0,
    batches: usize = 0,
    program: sas.ast.Program,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    scratch: std.heap.ArenaAllocator,
    outputs: []Output,
    budget: *sas.engine.Budget,
    raw: []u8 = &.{},
    selected: usize = 0,
    rows: usize = 0,
    checked: usize,

    fn problem(self: *Transfer, e: anyerror) Error {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        if (e == error.QueryCanceled) return sas.engine.cancel.report(self.d);
        return self.d.fail(error.ExecError, 0, "Streaming DATA step failed ({t})", .{e});
    }

    fn concat(self: *const Transfer) bool {
        return !self.independent and self.tables.len > 1;
    }

    fn nextMember(ctx: *anyopaque, index: usize, predicate: ?*const sas.ast.Expr) Error!?[]const sas.Value {
        const self: *Transfer = @ptrCast(@alignCast(ctx));
        // Scan only new diagnostics. Re-reading the whole log per row is quadratic.
        if (self.d.errSince(self.checked)) return null;
        self.checked = self.d.count();
        const cursor = &self.cursors[if (self.independent) index else 0];
        const t = self.tables[index];
        if (cursor.scan == null) try cursor.open(self, t);
        while (cursor.matched < t.range.last) {
            if (!(cursor.input.nextValues(cursor.cells) catch |e| return self.problem(e))) break;
            cursor.rows += 1;
            self.rows += 1;
            if (predicate) |expr| {
                // Each input counts matches independently, before BY processing.
                _ = self.scratch.reset(.retain_capacity);
                for (cursor.cells, 0..) |cell, i| try cursor.filter.setAt(i, cell);
                var ev = sas.eval.Evaluator{ .arena = self.scratch.allocator(), .pdv = &cursor.filter, .diags = self.d, .call_fn = &sas.functions.dispatch };
                if (!(try ev.eval(expr)).whereTruthy()) continue;
            }
            if (!t.range.accept(&cursor.matched)) continue;
            self.selected += 1;
            return cursor.cells;
        }
        if (cursor.matched != t.range.last and cursor.rows != t.source.count().?) return self.problem(error.IncompleteRead);
        cursor.close(self);
        self.finished += 1;
        return null;
    }

    fn next(ctx: *anyopaque, predicate: ?*const sas.ast.Expr) Error!?sas.exec.RowStream.Row {
        const self: *Transfer = @ptrCast(@alignCast(ctx));
        while (self.finished < self.tables.len) {
            const index = self.finished;
            if (try nextMember(ctx, index, predicate)) |cells| return .{ .member = index, .cells = cells };
            if (index == self.finished) return null; // step diagnostic
        }
        return null;
    }

    fn admit(ctx: *anyopaque, _: *const Dataset, pdv: *const Pdv, names: []const []const u8) Error!bool {
        const self: *Transfer = @ptrCast(@alignCast(ctx));
        // Check every descriptor before opening the first writer or reader.
        if (self.outputs[0].target != null) {
            for (self.program) |stmt| if (!stableAssignments(pdv, stmt)) return false;
        }
        for (self.outputs) |*out| {
            const target = out.target orelse continue;
            const ds = &out.ds;
            if (ds.columns.items.len != names.len) return self.problem(error.SchemaMismatch);
            if (out.options.len != 0) {
                out.projection = .{ .names = try self.arena.dupe([]const u8, names) };
                const project = &out.projection.?;
                try project.bind(self.arena, ds, out.options, self.d, names);
                if (self.d.hasStepErrors()) return error.ExecError;
                if (project.predicate) |expr| if (!local(expr, .data_where)) return false;
            }
            if (sas.engine.work.rowWidth(ds) == null) return false;
            if (target == .native and ds.columns.items.len > sas.sas7bdat.max_writer_columns)
                return self.d.fail(error.ExecError, 0, "Native output supports at most {d} columns in one attributes subheader", .{sas.sas7bdat.max_writer_columns});
        }
        for (self.cursors, 0..) |*cursor, i| try cursor.open(self, self.tables[i]);
        var width: usize = 0;
        for (self.outputs) |*out| if (out.target) |target| {
            out.writer = sas.engine.output.Writer.open(self.budget, self.io, target, &out.ds) catch |e| return self.problem(e);
            if (target == .native) width = @max(width, out.writer.?.width);
        };
        if (width != 0) self.raw = try self.allocator.alloc(u8, width);
        return true;
    }

    fn append(ctx: *anyopaque, ds: *const Dataset, pdv: *const Pdv, names: []const []const u8) Error!void {
        const self: *Transfer = @ptrCast(@alignCast(ctx));
        const out = for (self.outputs) |*o| {
            if (&o.ds == ds) break o;
        } else return self.problem(error.SchemaMismatch);
        if (out.target == null) return;
        const writer = &out.writer.?;
        var fields = names;
        if (out.projection) |*p| {
            fields = p.names;
            if (p.predicate) |expr| {
                _ = self.scratch.reset(.retain_capacity);
                for (p.sources, 0..) |name, i| try p.filter.setAt(i, pdv.get(name) orelse return self.problem(error.MissingColumn));
                var ev = sas.eval.Evaluator{ .arena = self.scratch.allocator(), .pdv = &p.filter, .diags = self.d, .call_fn = &sas.functions.dispatch };
                if (!(try ev.eval(expr)).whereTruthy()) return;
            }
        }
        if (writer.target == .work) {
            const raw = writer.target.work.reserve() catch |e| return self.problem(e);
            sas.engine.work.pack(ds, pdv, fields, raw) catch |e| return self.problem(e);
            writer.rows_written += 1;
        } else {
            // Native writers share a single scratch row, sized for the widest.
            const raw = self.raw[0..writer.width];
            sas.engine.work.pack(ds, pdv, fields, raw) catch |e| return self.problem(e);
            writer.writeRawRow(raw) catch |e| return self.problem(e);
        }
    }
};

pub fn run(a: std.mem.Allocator, io: std.Io, d: *sas.diag.Diagnostics, inputs: []const Table, source: Source, outputs: []Output, titles: *const sas.sql.Titles, program: sas.ast.Program, declared: []const sas.exec.DeclVar, budget: *sas.engine.Budget) (Error || error{Fallback})!?Result {
    const independent = source.independentCursors();
    const tables = if (source == .direct) inputs[0..source.direct.drivers] else inputs;
    var lib = sas.exec.Library.init(a);
    lib.diags = d;
    var total: usize = 0;
    for (inputs) |t| {
        std.debug.assert(t.descriptor.rowCount() == 0);
        try lib.putInput(t.descriptor.name, t.descriptor);
        total = std.math.add(usize, total, t.source.count().?) catch return d.fail(error.ExecError, 0, "SET observation count overflow", .{});
    }
    var pdv = Pdv.init(a);
    var ev = sas.eval.Evaluator{ .arena = a, .pdv = &pdv, .diags = d, .call_fn = &sas.functions.dispatch };
    var ex = sas.exec.Executor.init(a, &pdv, d, &ev, &lib);
    ex.declared = declared;
    const out = &outputs[0].ds;
    const extras = try a.alloc(*Dataset, outputs.len - 1);
    for (extras, outputs[1..]) |*slot, *o| slot.* = &o.ds;
    ex.extra_outs = extras;
    for (program) |stmt| if (stmt == .file) {
        if (d.delivery == null) return error.Fallback;
        var text: std.ArrayList(u8) = .empty;
        try titles.emitTitles(a, &text);
        ex.print_titles = text.items;
        break;
    };
    const alloc = budget.allocator();
    var access = sas.engine.direct.Access{
        .io = io,
        .budget = budget,
        .arena = std.heap.ArenaAllocator.init(alloc),
        .sources = &.{},
        .single_pass = program.len > 0 and program[program.len - 1] == .stop,
    };
    defer access.deinit();
    if (source == .direct) {
        const sources = try access.arena.allocator().alloc(batch.Source, inputs.len - tables.len);
        for (inputs[tables.len..], sources) |t, *s| s.* = t.source;
        access.sources = sources;
        for (inputs) |t| try ex.nobs_phys.put(a, t.descriptor, t.source.count().?);
    }
    const cursors = try alloc.alloc(Cursor, if (independent) tables.len else @min(1, tables.len));
    defer alloc.free(cursors);
    @memset(cursors, .{});
    var tx = Transfer{
        .independent = independent,
        .cursors = cursors,
        .io = io,
        .d = d,
        .tables = tables,
        .program = program,
        .allocator = alloc,
        .arena = a,
        .scratch = std.heap.ArenaAllocator.init(alloc),
        .outputs = outputs,
        .budget = budget,
        .checked = d.count(),
    };
    defer for (cursors) |*cursor| cursor.close(&tx);
    defer alloc.free(tx.raw);
    defer tx.scratch.deinit();
    defer for (outputs) |*o| if (o.writer) |*w| w.deinit(io);
    ev.queue_allocator = alloc;
    defer {
        var queues = ev.lag.valueIterator();
        while (queues.next()) |q| {
            for (q.items) |v| if (v == .str) alloc.free(v.str);
            q.deinit(alloc);
        }
    }
    if (source == .infile) ex.io = io else if (source != .direct or tables.len == 0) ex.nobs_total = total;
    ex.stream = .{ .scratch = alloc, .context = &tx, .admit = Transfer.admit, .next = Transfer.next, .next_member = Transfer.nextMember, .append = Transfer.append };
    if (source == .direct) ex.stream.?.direct = &access;
    d.beginPut(&ex.log);
    const result = ex.run(program, out);
    try d.endPut();
    if (d.delivery) |delivery| {
        try delivery.out.appendSlice(d.arena, ex.print_out.items);
        try delivery.checkpoint(outputs[0].target != null);
    }
    result catch |err| {
        if (err == error.OutOfMemory and budget.exceeded and ex.n_iter != 0)
            return d.fail(error.ExecError, 0, "MEMSIZE={d} is too small for DATA step iteration {d}", .{ budget.limit, ex.n_iter });
        return err;
    };
    if (ex.stream.?.declined) {
        for (cursors) |cursor| std.debug.assert(cursor.scan == null);
        for (outputs) |o| std.debug.assert(o.writer == null);
        return error.Fallback;
    }
    if (d.hasStepErrors()) return null;
    if (source == .direct) {
        // STOP can end the step before the sequential driver reaches EOF.
        tx.rows += access.probes;
        tx.selected += access.hits;
    } else if (tables.len > 0) {
        if (!ex.stream.?.stopped and tx.finished != tables.len) return tx.problem(error.IncompleteRead);
    } else if (source == .generated or source == .cards) {
        tx.rows = if (source == .cards) ex.li.cur else 0;
        tx.selected = tx.rows;
    } else {
        tx.rows = ex.stream.?.records_read;
        tx.selected = ex.stream.?.inputs;
    }
    var written: usize = 0;
    for (outputs) |*o| if (o.writer) |*w| {
        std.debug.assert(o.ds.rowCount() == 0);
        w.finish(false) catch |e| return tx.problem(e);
        o.rows = w.rows_written;
        written += o.rows;
    };
    return .{
        .rows_in = tx.rows,
        .rows_out = written,
        .batches = tx.batches,
        .selected = tx.selected,
        .probes = access.probes,
        .hits = access.hits,
        .index_bytes = access.index_bytes,
    };
}
