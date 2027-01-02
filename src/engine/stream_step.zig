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

pub const Source = union(enum) { dataset: []const u8, infile };
pub const Table = struct { source: sas.engine.batch.Source, descriptor: *Dataset };

/// Check spelling as well as the AST. The parser can lower unsupported
/// instructions to inert nodes, and SET options need their own read rules.
pub fn sourceOf(body: []const Token) ?Source {
    var source: ?Source = null;
    for (body, 0..) |t, i| {
        if (i > 0 and body[i - 1].tag != .semicolon) continue;
        if (t.tag == .semicolon or t.tag == .eof) continue;
        if (t.tag != .name) return null;
        if (i + 1 < body.len and (body[i + 1].tag == .eq or body[i + 1].tag == .plus)) continue;
        if (eqi(t.text, "infile")) {
            if (source != null) return null;
            source = .infile;
            continue;
        }
        if (eqi(t.text, "input")) {
            if (source == null or source.? != .infile) return null;
            continue;
        }
        if (eqi(t.text, "set")) {
            if (source != null or i + 2 >= body.len or body[i + 1].tag != .name) return null;
            var j = i + 2;
            while (j < body.len and body[j].tag != .semicolon) : (j += 3) {
                if (j + 2 >= body.len or (!eqi(body[j].text, "end") and !eqi(body[j].text, "nobs")) or
                    body[j + 1].tag != .eq or body[j + 2].tag != .name) return null;
            }
            if (j == body.len) return null;
            source = .{ .dataset = body[i + 1].text };
            continue;
        }
        for ([_][]const u8{ "if", "else", "do", "end", "by", "put", "putlog", "file", "output", "delete", "keep", "drop", "rename", "retain", "length", "label", "format", "informat", "where", "run" }) |keyword| {
            if (eqi(t.text, keyword)) break;
        } else return null;
    }
    return source;
}

// Stateful queues run only inside the ordered program, never while
// looking ahead for a WHERE match or initializing a retained variable.
fn local(e: *const sas.ast.Expr, context: rules.Context) bool {
    switch (e.*) {
        .num, .str, .missing, .variable => return true,
        .array_ref => return false,
        .unary => |u| return local(u.operand, context),
        .binary => |b| return local(b.lhs, context) and local(b.rhs, context),
        .call => |c| {
            for (c.args) |*arg| if (!local(arg, context)) return false;
            return rules.lookup(c.name, context) != null;
        },
    }
}

fn allowed(s: sas.ast.Stmt) bool {
    return switch (s) {
        .assign => |x| local(x.value, .data_row),
        .if_ => |x| local(x.cond, .data_row) and (x.then_branch == null or allowed(x.then_branch.?.*)) and
            (x.else_branch == null or allowed(x.else_branch.?.*)),
        .do_ => |block| blk: {
            if (block.header != .simple) break :blk false;
            for (block.body) |stmt| if (!allowed(stmt)) break :blk false;
            break :blk true;
        },
        .put => |items| blk: {
            for (items) |item| switch (item) {
                .array_elem, .hold => break :blk false,
                .col_expr => |e| if (!local(e, .data_row)) break :blk false,
                else => {},
            };
            break :blk true;
        },
        .output => |names| names.len == 0,
        .delete, .null_stmt => true,
        else => false,
    };
}

pub fn supported(program: sas.ast.Program, source: Source) bool {
    var file = false;
    var seen = false;
    for (program) |s| switch (s) {
        .set => |names| {
            if (source != .dataset or seen or names.len == 0 or !eqi(source.dataset, names[0])) return false;
            for (names[1..]) |opt| if (!std.mem.startsWith(u8, opt, "\x00end=") and !std.mem.startsWith(u8, opt, "\x00nobs=")) return false;
            seen = true;
        },
        .infile => |inf| {
            if (source != .infile or file or inf.inline_data) return false;
            // PAD uses the shared fixed-width reader and a virtual LRECL.
            // Delimited input has a separate cursor and short-field rules.
            if (inf.pad and (inf.dsd or inf.dlm != null or inf.linesize != null)) return false;
            file = true;
        },
        .input => |items| {
            // One unconditional INPUT per iteration. Record pointers,
            // held buffers and array subscripts need a different lifetime.
            if (!file or seen) return false;
            for (items) |it| if (it.name.len == 0 or it.arr_index != null or it.col_expr != null) return false;
            seen = true;
        },
        .file => |f| if (!f.print_log) return false,
        .where_ => |e| if (source != .dataset or !local(e, .data_where)) return false,
        .by => if (source != .dataset) return false,
        .retain => |items| for (items) |item| {
            if (item.init) |v| if (!local(v, .retain_init)) return false;
        },
        .length_pos, .drop, .keep, .rename, .format, .informat, .null_stmt => {},
        else => if (!seen or !allowed(s)) return false,
    };
    return seen;
}

const batch = sas.engine.batch;
pub const Result = struct { rows_in: usize, rows_out: usize, batches: usize, selected: usize };

// A RETAIN, an earlier branch or a character LAG can leave a numeric
// placeholder in the compiled PDV. The interpreter can correct a guessed
// type on first assignment. A fixed-width writer cannot change its schema.
fn rowType(pdv: *const Pdv, e: *const sas.ast.Expr) ?sas.pdv.VarType {
    return switch (e.*) {
        .num, .missing, .unary => .num,
        .str => .char,
        .binary => |b| if (b.op == .concat) .char else .num,
        .variable => |name| if (pdv.indexOf(name)) |i| pdv.vars.items[i].type else .num,
        .array_ref => null,
        .call => |c| {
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
        .if_ => |x| {
            if (x.then_branch) |b| if (!stableAssignments(pdv, b.*)) return false;
            if (x.else_branch) |b| if (!stableAssignments(pdv, b.*)) return false;
        },
        .do_ => |block| for (block.body) |child| if (!stableAssignments(pdv, child)) return false,
        else => {},
    }
    return true;
}

const Transfer = struct {
    io: std.Io,
    d: *sas.diag.Diagnostics,
    table: ?Table,
    projection: ?batch.Projection = null,
    program: sas.ast.Program,
    scan: ?batch.Scan = null,
    input: batch.Rows = undefined,
    allocator: std.mem.Allocator,
    cells: []sas.Value,
    filter: Pdv,
    scratch: std.heap.ArenaAllocator,
    target: ?sas.engine.output.Target,
    budget: *sas.engine.Budget,
    writer: ?sas.engine.output.Writer = null,
    raw: []u8 = &.{},
    selected: usize = 0,
    rows: usize = 0,
    checked: usize,

    fn problem(self: *Transfer, e: anyerror) Error {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        if (e == error.QueryCanceled) return sas.engine.cancel.report(self.d);
        return self.d.fail(error.ExecError, 0, "Streaming DATA step failed ({t})", .{e});
    }

    fn next(ctx: *anyopaque, predicate: ?*const sas.ast.Expr) Error!?[]const sas.Value {
        const self: *Transfer = @ptrCast(@alignCast(ctx));
        // Scan only new diagnostics. Re-reading the entire log at each
        // SET makes repeated conversion notes quadratic.
        if (self.d.errSince(self.checked)) return null;
        self.checked = self.d.count();
        while (self.input.nextValues(self.cells) catch |e| return self.problem(e)) {
            self.rows += 1;
            const expr = predicate orelse {
                self.selected += 1;
                return self.cells;
            };
            // WHERE sees only the incoming observation. Rejected rows do
            // not advance _N_ or accumulate temporary strings in the PDV.
            _ = self.scratch.reset(.retain_capacity);
            for (self.cells, 0..) |cell, i| try self.filter.setAt(i, cell);
            var ev = sas.eval.Evaluator{ .arena = self.scratch.allocator(), .pdv = &self.filter, .diags = self.d, .call_fn = &sas.functions.dispatch };
            if ((try ev.eval(expr)).whereTruthy()) {
                self.selected += 1;
                return self.cells;
            }
        }
        return null;
    }

    fn admit(ctx: *anyopaque, ds: *const Dataset, pdv: *const Pdv) Error!bool {
        const self: *Transfer = @ptrCast(@alignCast(ctx));
        if (self.target != null) {
            if (sas.engine.work.rowWidth(ds) == null) return false;
            for (self.program) |stmt| if (!stableAssignments(pdv, stmt)) return false;
        }
        // From here on a resource or I/O failure is terminal. Even an
        // empty result needs a writer for its descriptor.
        if (self.table) |table| {
            self.scan = batch.Scan.open(self.budget, table.source, self.projection.?, .all, 1024) catch |e| {
                if (e == error.MemoryBudgetTooSmall) return self.d.fail(error.ExecError, 0, "MEMSIZE={d} is too small for DATA step batches", .{self.budget.limit});
                return self.problem(e);
            };
            self.input = .{ .scan = &self.scan.? };
        }
        if (self.target) |target| {
            if (target == .native and ds.columns.items.len > sas.sas7bdat.max_writer_columns)
                return self.d.fail(error.ExecError, 0, "Native output supports at most {d} columns in one attributes subheader", .{sas.sas7bdat.max_writer_columns});
            self.writer = sas.engine.output.Writer.open(self.budget, self.io, target, ds) catch |e| return self.problem(e);
            if (target == .native) self.raw = try self.allocator.alloc(u8, self.writer.?.width);
        }
        return true;
    }

    fn append(ctx: *anyopaque, ds: *const Dataset, pdv: *const Pdv, names: []const []const u8) Error!void {
        const self: *Transfer = @ptrCast(@alignCast(ctx));
        if (self.target == null) return;
        const writer = &self.writer.?;
        if (writer.target == .work) {
            // The spool already owns a row slot. Pack directly into it
            // instead of reserving a second copy of a potentially wide row.
            const raw = writer.target.work.reserve() catch |e| return self.problem(e);
            sas.engine.work.pack(ds, pdv, names, raw) catch |e| return self.problem(e);
            writer.rows_written += 1;
        } else {
            sas.engine.work.pack(ds, pdv, names, self.raw) catch |e| return self.problem(e);
            writer.writeRawRow(self.raw) catch |e| return self.problem(e);
        }
    }
};

pub fn run(a: std.mem.Allocator, io: std.Io, d: *sas.diag.Diagnostics, table: ?Table, out: *Dataset, target: ?sas.engine.output.Target, titles: *const sas.sql.Titles, program: sas.ast.Program, declared: []const sas.exec.DeclVar, budget: *sas.engine.Budget) (Error || error{Fallback})!?Result {
    var lib = sas.exec.Library.init(a);
    lib.diags = d;
    if (table) |t| try lib.putInput(t.descriptor.name, t.descriptor);
    var pdv = Pdv.init(a);
    var ev = sas.eval.Evaluator{ .arena = a, .pdv = &pdv, .diags = d, .call_fn = &sas.functions.dispatch };
    var ex = sas.exec.Executor.init(a, &pdv, d, &ev, &lib);
    ex.declared = declared;
    for (program) |stmt| if (stmt == .file) {
        if (d.delivery == null) return error.Fallback;
        var text: std.ArrayList(u8) = .empty;
        try titles.emitTitles(a, &text);
        ex.print_titles = text.items;
        break;
    };
    const alloc = budget.allocator();
    const count = if (table) |t| t.descriptor.columns.items.len else 0;
    const columns = try alloc.alloc(usize, count);
    defer alloc.free(columns);
    for (columns, 0..) |*col, i| col.* = i;
    const schema = if (table) |t| batch.fileSchema(alloc, t.source, columns) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return d.fail(error.ExecError, 0, "DATA step input schema failed ({t})", .{e});
    } else null;
    defer if (schema) |cols| alloc.free(cols);
    var tx = Transfer{
        .io = io,
        .d = d,
        .table = table,
        .projection = if (schema) |cols| .{ .columns = columns, .schema = cols } else null,
        .program = program,
        .allocator = alloc,
        .cells = try alloc.alloc(sas.Value, count),
        .filter = Pdv.init(a),
        .scratch = std.heap.ArenaAllocator.init(alloc),
        .target = target,
        .budget = budget,
        .checked = d.count(),
    };
    defer alloc.free(tx.cells);
    defer if (tx.scan) |*scan| scan.batch.deinit();
    defer alloc.free(tx.raw);
    defer tx.scratch.deinit();
    defer if (tx.writer) |*w| w.deinit(io);
    if (table) |t| for (t.descriptor.columns.items, 0..) |c, i| {
        if (try tx.filter.define(c.name, c.type) != i) return tx.problem(error.DuplicateColumn);
        if (c.len) |len| tx.filter.vars.items[i].len = len;
    };
    ev.queue_allocator = alloc;
    defer {
        var queues = ev.lag.valueIterator();
        while (queues.next()) |q| {
            for (q.items) |v| if (v == .str) alloc.free(v.str);
            q.deinit(alloc);
        }
    }
    if (table) |t| ex.nobs_total = t.source.count() else ex.io = io;
    ex.stream = .{ .scratch = alloc, .context = &tx, .admit = Transfer.admit, .next = Transfer.next, .append = Transfer.append };
    d.beginPut(&ex.log);
    const result = ex.run(program, out);
    try d.endPut();
    if (d.delivery) |delivery| {
        try delivery.out.appendSlice(d.arena, ex.print_out.items);
        try delivery.checkpoint(target != null);
    }
    result catch |err| {
        if (err == error.OutOfMemory and budget.exceeded and ex.n_iter != 0)
            return d.fail(error.ExecError, 0, "MEMSIZE={d} is too small for DATA step iteration {d}", .{ budget.limit, ex.n_iter });
        return err;
    };
    if (ex.stream.?.declined) {
        std.debug.assert(tx.scan == null and tx.writer == null);
        return error.Fallback;
    }
    if (d.hasStepErrors()) return null;
    if (table) |t| {
        if (tx.rows != t.source.count()) return tx.problem(error.IncompleteRead);
        std.debug.assert(t.descriptor.rowCount() == 0);
    } else {
        tx.rows = ex.stream.?.records_read;
        tx.selected = ex.stream.?.inputs;
    }
    std.debug.assert(out.rowCount() == 0);
    if (tx.writer) |*w| w.finish(false) catch |e| return tx.problem(e);
    return .{
        .rows_in = tx.rows,
        .rows_out = if (tx.writer) |w| w.rows_written else 0,
        .batches = if (tx.scan) |scan| scan.batches else 0,
        .selected = tx.selected,
    };
}
