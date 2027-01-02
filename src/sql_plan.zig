//! Bind a single CREATE TABLE SELECT before any input is loaded.
//! The SQL parser owns the grammar. Expressions use the ordinary evaluator
//! with permanent name slots and a recyclable arena for each candidate.
const std = @import("std");
const sas = @import("sas");
const rules = @import("engine/expression_rules.zig");
const batch = sas.engine.batch;
const ct = sas.engine.column_table;
const Budget = sas.engine.Budget;
const Dataset = sas.dataset.Dataset;
const Column = sas.dataset.Column;
const Group = @import("sql_group.zig").Group;
const Select = sas.sql.StreamSelect;
const Expr = sas.ast.Expr;
const Value = sas.Value;
const eq = std.ascii.eqlIgnoreCase;
const Allocator = std.mem.Allocator;
const order = sas.engine.order;
const SortKey = sas.engine.external_sort.SortKey;
const Probe = @import("sql_subquery.zig").Probe;

// A correlated child feeds a scalar or membership test directly. It
// never installs a dataset or writes a result file per outer row.
pub const Writer = struct {
    file: ?*sas.engine.output.Writer = null,
    probe: ?*Probe = null,
    width: usize,
    rows_written: usize = 0,

    pub fn writeRawRow(self: *Writer, raw: []const u8) anyerror!void {
        if (self.file) |file| try file.writeRawRow(raw) else try self.probe.?.accept(raw);
        self.rows_written += 1;
    }
};
const Ref = struct { pos: usize, slot: usize };

const Side = struct {
    ds: *Dataset,
    qualifier: []const u8,
    cols: std.ArrayList(usize) = .empty,
    refs: std.ArrayList(Ref) = .empty,
    // The left keys can come from any earlier table in the chain.
    slots: []usize = &.{},
    scan_join: bool = false,
    condition: ?*const Expr = null,
    keep_left: bool = false,
    keep_right: bool = false,

    fn project(self: *Side, col: usize) !usize {
        for (self.cols.items, 0..) |index, pos| if (index == col) return pos;
        try self.cols.append(self.ds.arena, col);
        return self.cols.items.len - 1;
    }

    fn bind(self: *Side, pdv: *sas.pdv.Pdv, col: usize, name: []const u8) !Column {
        const c = self.ds.columns.items[col];
        const pos = try self.project(col);
        if (pdv.indexOf(name) == null) {
            const slot = try pdv.define(name, c.type);
            pdv.vars.items[slot].len = c.len orelse 0;
            try self.refs.append(self.ds.arena, .{ .pos = pos, .slot = slot });
        }
        return c;
    }

    fn moveKey(self: *Side, col: usize, target: usize) void {
        const pos = std.mem.indexOfScalar(usize, self.cols.items, col).?;
        std.mem.swap(usize, &self.cols.items[target], &self.cols.items[pos]);
        for (self.refs.items) |*r| {
            if (r.pos == target) r.pos = pos else if (r.pos == pos) r.pos = target;
        }
    }

    fn load(self: Side, pdv: *sas.pdv.Pdv, cells: ?[]const Value) void {
        for (self.refs.items) |ref| {
            const v = &pdv.vars.items[ref.slot];
            v.value = if (cells) |row| row[ref.pos] else if (v.type == .num) Value.missing else .{ .str = "" };
        }
    }

    fn projection(self: Side, a: Allocator, source: batch.Source) !batch.Projection {
        return .{ .columns = self.cols.items, .schema = try batch.fileSchema(a, source, self.cols.items) };
    }
};

pub const Metrics = struct {
    rows: usize = 0,
    batches: usize = 0,
    join: sas.engine.join.Metrics = .{},
    group: ?sas.engine.aggregate.Metrics = null,
    having_rows: usize = 0,
    staged_bytes: u64 = 0,
    distinct_write: u64 = 0,
    remerge_write: u64 = 0,
    output: usize = 0,
    order_runs: usize = 0,
    order_write: u64 = 0,
    duplicates: usize = 0,

    pub fn record(self: *Metrics, result: order.Result) void {
        self.order_runs += result.stats.runs_created;
        self.order_write += result.pool.bytes_written_disk;
        self.duplicates += result.stats.duplicates_dropped;
    }
};

const Bound = struct { expr: *const Expr, inclusive: bool };
const Lookup = struct {
    equality: ?struct { col: usize, slot: usize } = null,
    range: ?usize = null,
    lower: ?Bound = null,
    upper: ?Bound = null,
    exact: bool = true,

    fn width(self: Lookup) usize {
        return @as(usize, @intFromBool(self.equality != null)) + @as(usize, @intFromBool(self.range != null));
    }

    // Only necessary conjuncts can restrict the input. In particular,
    // never extract a key from inside an OR or NOT.
    fn collect(self: *Lookup, plan: *Plan, e: *const Expr) void {
        if (e.* == .binary and e.binary.op == .@"and") {
            self.collect(plan, e.binary.lhs);
            self.collect(plan, e.binary.rhs);
        } else if (!self.term(plan, e)) self.exact = false;
    }

    fn term(self: *Lookup, plan: *Plan, e: *const Expr) bool {
        if (e.* != .binary) return false;
        const b = e.binary;
        switch (b.op) {
            .eq, .lt, .le, .gt, .ge => {},
            else => return false,
        }
        const operands = [_]*const Expr{ b.lhs, b.rhs };
        for (operands, 0..) |inner, k| {
            if (inner.* != .variable) continue;
            const ref = plan.resolve(inner.variable) catch continue;
            if (ref.side != 0) continue;
            const outer = operands[1 - k];
            const c = plan.sides[0].ds.columns.items[ref.col];
            if (outer.* == .variable) {
                const slot = plan.pdv.indexOf(outer.variable) orelse continue;
                for (plan.params.items) |param| {
                    if (param.slot == slot and param.column.type == c.type) break;
                } else continue;
                if (b.op == .eq) {
                    if (self.equality != null or self.range == ref.col) return false;
                    self.equality = .{ .col = ref.col, .slot = slot };
                    return true;
                }
            } else if (b.op == .eq or c.type != .num or !outerNumber(plan, outer)) continue;
            if (self.equality != null and self.equality.?.col == ref.col) return false;
            if (self.range != null and self.range.? != ref.col) return false;
            self.range = ref.col;
            const lower = (b.op == .ge or b.op == .gt) != (k == 1);
            const dest = if (lower) &self.lower else &self.upper;
            if (dest.* != null) return false;
            dest.* = .{ .expr = outer, .inclusive = b.op == .ge or b.op == .le };
            return true;
        }
        return false;
    }

    fn outerNumber(plan: *Plan, e: *const Expr) bool {
        switch (e.*) {
            .num, .missing => return true,
            .variable => |name| {
                const slot = plan.pdv.indexOf(name) orelse return false;
                for (plan.params.items) |param| if (param.slot == slot) return param.column.type == .num;
                return false;
            },
            .binary => |b| return (b.op == .add or b.op == .sub) and outerNumber(plan, b.lhs) and outerNumber(plan, b.rhs),
            else => return false,
        }
    }

    fn position(self: Lookup, stage: *Stage, ev: *sas.eval.Evaluator) !void {
        const index = &stage.index.?;
        const keys = stage.keys;
        if (self.equality) |key| keys[0] = ev.pdv.vars.items[key.slot].value;
        if (self.range == null) {
            try index.seek(keys);
        } else {
            const prefix = keys[0 .. keys.len - 1];
            if (self.lower) |lo| keys[prefix.len] = try ev.eval(lo.expr);
            index.cursor = try index.bound(if (self.lower != null) keys else prefix, if (self.lower) |lo| !lo.inclusive else false);
            if (self.upper) |hi| keys[prefix.len] = try ev.eval(hi.expr);
            const stop = try index.bound(if (self.upper != null) keys else prefix, if (self.upper) |hi| hi.inclusive else true);
            stage.stop = @max(index.cursor, stop);
        }
        stage.start = index.cursor;
    }
};

pub const Plan = struct {
    a: Allocator,
    pdv: sas.pdv.Pdv,
    sides: []Side,
    keys: []const SortKey = &.{},
    distinct: bool = false,
    hidden: std.ArrayList(Column) = .empty,
    note_hidden: bool = false,
    out: *Dataset,
    fields: std.ArrayList(*const Expr) = .empty,
    range: sas.io.ObservationRange = .{},
    predicate: ?*const Expr = null,
    group: ?*Group = null,
    probes: []Probe = &.{},
    parent: ?*Plan = null,
    params: std.ArrayList(struct { slot: usize, outer: usize, column: Column }) = .empty,
    lookup: ?Lookup = null,
    compound: ?struct {
        op: *const @import("sql_set.zig").Set,
        arms: [2]union(enum) { fixed: *sas.engine.work.Spool, dynamic: *Prepared } = undefined,
    } = null,
    joined: Dataset,
    calculated: std.ArrayList(struct { slot: usize, field: usize }) = .empty,
    calc_where: bool = false,
    row_having: ?*const Expr = null,

    pub const SourceColumn = struct { side: usize, col: usize };

    pub fn resolve(self: *Plan, name: []const u8) !SourceColumn {
        const dot = std.mem.lastIndexOfScalar(u8, name, '.');
        const bare = if (dot) |i| name[i + 1 ..] else name;
        var found: ?SourceColumn = null;
        for (self.sides, 0..) |*side, i| {
            if (dot != null and !eq(name[0..dot.?], side.qualifier)) continue;
            if (side.ds.indexOf(bare)) |col| {
                if (found != null) return error.Ineligible;
                found = .{ .side = i, .col = col };
            }
        }
        return found orelse error.Ineligible;
    }

    // A named local relation shadows an equally named outer one. Only
    // qualified references may cross a scope boundary.
    pub fn variable(self: *Plan, name: []const u8) error{ Ineligible, OutOfMemory }!Column {
        for (self.probes) |probe| if (eq(name, probe.name)) return probe.column();
        for (self.calculated.items) |item| {
            if (eq(self.pdv.vars.items[item.slot].name, name)) return self.out.columns.items[item.field];
        }
        const ref = self.resolve(name) catch {
            const parent = self.parent orelse return error.Ineligible;
            const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return error.Ineligible;
            for (self.sides) |side| if (eq(name[0..dot], side.qualifier)) return error.Ineligible;
            if (self.pdv.indexOf(name)) |slot| {
                for (self.params.items) |param| if (param.slot == slot) return param.column;
                return error.Ineligible;
            }
            const c = try parent.variable(name);
            const slot = try self.pdv.define(name, c.type);
            self.pdv.vars.items[slot].len = c.len orelse 0;
            try self.params.append(self.a, .{ .slot = slot, .outer = parent.pdv.indexOf(name).?, .column = c });
            return c;
        };
        return self.sides[ref.side].bind(&self.pdv, ref.col, name);
    }

    /// Admit only expressions whose type and storage are known without
    /// sampling a row. Stateful functions and unknown widths stay ordinary.
    pub fn describe(self: *Plan, e: *const Expr) error{ OutOfMemory, Ineligible }!Column {
        const num = Column{ .name = "", .type = .num };
        switch (e.*) {
            .num, .missing => return num,
            .str => |s| return .{ .name = "", .type = .char, .len = @max(1, s.len) },
            .variable => |name| return self.variable(name),
            .array_ref => return error.Ineligible,
            .unary => |u| _ = try self.describe(u.operand),
            .binary => |b| {
                const left = try self.describe(b.lhs);
                const right = try self.describe(b.rhs);
                if (b.op == .concat) {
                    if (left.type != .char or right.type != .char) return error.Ineligible;
                    const len = (left.len orelse return error.Ineligible) + (right.len orelse return error.Ineligible);
                    return .{ .name = "", .type = .char, .len = len };
                }
            },
            .call => |call| {
                if (eq(call.name, Select.case_name)) {
                    var result: ?Column = null;
                    for (call.args, 0..) |*arg, i| {
                        const c = try self.describe(arg);
                        if (i % 2 == 0 and i + 1 < call.args.len) continue;
                        if (result) |*prev| {
                            if (prev.type != c.type) return error.Ineligible;
                            if (c.type == .char) prev.len = @max(prev.len.?, c.len.?);
                        } else result = .{ .name = "", .type = c.type, .len = if (c.type == .char) c.len else null };
                    }
                    return result orelse error.Ineligible;
                }
                var first: ?Column = null;
                for (call.args) |*arg| {
                    const c = try self.describe(arg);
                    if (first == null) first = c;
                }
                const rule = rules.lookup(call.name, .sql_row) orelse return error.Ineligible;
                switch (rule.result) {
                    .numeric => return num,
                    .character => {
                        const c = first orelse return error.Ineligible;
                        if (c.type != .char) return error.Ineligible;
                        return .{ .name = "", .type = .char, .len = c.len };
                    },
                    .like_argument => return error.Ineligible,
                }
            },
        }
        return num;
    }

    fn add(self: *Plan, name: []const u8, e: *const Expr) !void {
        if (name.len == 0 or name.len > 32 or self.out.indexOf(name) != null) return error.Ineligible;
        const c = try self.describe(e);
        if (c.type == .char and ((c.len orelse 0) == 0 or c.len.? > sas.pdv.max_char_len)) return error.Ineligible;
        _ = try self.out.addColumnLike(name, c);
        try self.fields.append(self.a, e);
    }

    fn column(self: *Plan, name: []const u8, alias: ?[]const u8) !void {
        const e = try self.a.create(Expr);
        e.* = .{ .variable = name };
        const dot = std.mem.lastIndexOfScalar(u8, name, '.');
        try self.add(alias orelse if (dot) |i| name[i + 1 ..] else name, e);
    }

    fn star(self: *Plan, qualifier: ?[]const u8) !void {
        const before = self.fields.items.len;
        for (self.sides) |side| {
            if (qualifier) |q| if (!eq(q, side.qualifier)) continue;
            for (side.ds.columns.items) |c| {
                const name = if (self.sides.len > 1) try std.fmt.allocPrint(self.a, "{s}.{s}", .{ side.qualifier, c.name }) else c.name;
                try self.column(name, c.name);
            }
        }
        if (self.fields.items.len == before) return error.Ineligible;
    }

    pub fn init(a: Allocator, request: Select, inputs: []const *Dataset, parent: ?*Plan) !Plan {
        const q = request.q;
        const out = try a.create(Dataset);
        out.* = Dataset.init(a, request.output);
        const sides = try a.alloc(Side, inputs.len);
        var joined = Dataset.init(a, "_join");
        var plan = Plan{ .a = a, .pdv = sas.pdv.Pdv.init(a), .out = out, .sides = sides, .distinct = q.distinct, .parent = parent, .joined = undefined };
        for (inputs, sides, 0..) |ds, *side, i| {
            const prefix = request.qualifier(&joined, i);
            for (sides[0..i]) |prev| if (eq(prev.qualifier, prefix)) return error.Ineligible;
            side.* = .{ .ds = ds, .qualifier = prefix };
            if (i != 0) {
                const kind = q.joins[i - 1].kind;
                side.keep_left = kind == .left or kind == .full;
                side.keep_right = kind == .right or kind == .full;
                const pairs = if (kind == .cross) null else try request.joinKeys(a, i, &joined, ds, prefix);
                if (pairs) |keys| {
                    side.slots = try a.alloc(usize, keys.len);
                    plan.sides = sides[0..i];
                    for (keys, 0..) |pair, k| {
                        const name = joined.columns.items[pair.left].name;
                        _ = try plan.variable(name);
                        side.slots[k] = plan.pdv.indexOf(name).?;
                        if (try side.project(pair.right) != k) return error.Ineligible;
                    }
                } else {
                    // Retain the first necessary equality for indexed
                    // INNER/LEFT lookups, then check the complete ON.
                    side.scan_join = true;
                    if (kind != .cross and !side.keep_right) {
                        if (try request.joinPrefix(a, i, &joined, ds, prefix)) |pair| {
                            side.scan_join = false;
                            const name = joined.columns.items[pair.left].name;
                            plan.sides = sides[0..i];
                            _ = try plan.variable(name);
                            side.slots = try a.alloc(usize, 1);
                            side.slots[0] = plan.pdv.indexOf(name).?;
                            _ = try side.project(pair.right);
                        }
                    }
                    plan.sides = sides[0 .. i + 1];
                    if (q.joins[i - 1].on) |span| {
                        side.condition = try Select.expression(a, span) orelse return error.Ineligible;
                    }
                    if (side.cols.items.len == 0) _ = try side.project(0);
                }
            }
            if (inputs.len > 1) try Select.extend(&joined, prefix, ds);
        }
        plan.sides = sides;
        plan.joined = joined;
        return plan;
    }

    fn resultExpr(self: *Plan, span: []const sas.lexer.Token) !*const Expr {
        if (!Select.calculated(span)) return try Select.expression(self.a, span) orelse error.Ineligible;
        var tokens: std.ArrayList(sas.lexer.Token) = .empty;
        var i: usize = 0;
        while (i < span.len) : (i += 1) {
            if (span[i].tag != .name or !eq(span[i].text, "calculated")) {
                try tokens.append(self.a, span[i]);
                continue;
            }
            i += 1;
            if (i == span.len or span[i].tag != .name) return error.Ineligible;
            const pos = self.out.indexOf(span[i].text) orelse return error.Ineligible;
            const name = try std.fmt.allocPrint(self.a, "\x01calc{d}", .{pos});
            if (self.pdv.indexOf(name) == null) {
                const c = self.out.columns.items[pos];
                const slot = try self.pdv.define(name, c.type);
                try self.calculated.append(self.a, .{ .slot = slot, .field = pos });
            }
            try tokens.append(self.a, .{ .tag = .name, .text = name });
        }
        return try Select.expression(self.a, tokens.items) orelse error.Ineligible;
    }

    fn evaluateAliases(self: *Plan, ev: *sas.eval.Evaluator) !void {
        for (self.calculated.items) |item| {
            self.pdv.vars.items[item.slot].value = try ev.eval(self.fields.items[item.field]);
        }
    }

    pub fn bind(plan: *Plan, request: Select, probes: []Probe) !void {
        const a = plan.a;
        const q = request.q;
        const out = plan.out;
        const sides = plan.sides;
        plan.probes = probes;
        for (probes) |*probe| {
            defer plan.sides = sides;
            if (probe.on_side) |i| plan.sides = sides[0 .. i + 1];
            try probe.bind(plan);
        }
        for (sides, 0..) |side, i| {
            const on = side.condition orelse continue;
            defer plan.sides = sides;
            plan.sides = sides[0 .. i + 1];
            _ = try plan.describe(on);
        }
        const left = sides[0].ds;
        const descriptor = if (sides.len == 1) left else &plan.joined;
        const where = if (q.where) |raw| try Select.whereAliases(a, descriptor, q, raw) else null;
        if (where) |span| {
            plan.calc_where = Select.calculated(span);
            if (!plan.calc_where) {
                plan.predicate = try Select.expression(a, span) orelse return error.Ineligible;
                _ = try plan.describe(plan.predicate.?);
            } else {
                for (probes) |probe| if (!probe.filter and probe.on_side == null) return error.Ineligible;
            }
        }
        if (request.grouped()) {
            plan.group = try Group.bind(plan, request, descriptor);
            if (sides[0].cols.items.len == 0) _ = try sides[0].project(0);
            return;
        }
        if (q.star) try plan.star(null);
        for (q.items) |item| {
            if (item.is_star) {
                try plan.star(item.star_qual);
            } else if (item.col) |name| {
                try plan.column(name, item.alias);
            } else {
                const expr = try plan.resultExpr(item.expr_toks orelse return error.Ineligible);
                const alias = item.alias orelse try std.fmt.allocPrint(a, "_col{d}", .{plan.fields.items.len + 1});
                try plan.add(alias, expr);
                const c = &out.columns.items[out.columns.items.len - 1];
                if (c.type == .char and expr.* != .variable and !(expr.* == .call and eq(expr.call.name, Select.case_name)))
                    c.len = try Select.charWidth(a, descriptor, item.expr_toks.?) orelse return error.Ineligible;
            }
        }
        if (plan.fields.items.len == 0 or left.columns.items.len == 0) return error.Ineligible;
        if (plan.calc_where) {
            plan.predicate = try plan.resultExpr(where.?);
            _ = try plan.describe(plan.predicate.?);
        }
        if (request.row_having) |span| {
            plan.row_having = try plan.resultExpr(span);
            _ = try plan.describe(plan.row_having.?);
        }
        try plan.bindOrder(request);
        if (sides[0].cols.items.len == 0) _ = try sides[0].project(0);
        // Filtering keeps the leading sort keys that survive projection.
        if (sides.len == 1 and plan.keys.len == 0) {
            if (left.sorted_by) |keys| {
                var kept: std.ArrayList(sas.dataset.SortedKey) = .empty;
                for (keys) |key| {
                    const mapped = for (plan.fields.items, out.columns.items) |expr, c| {
                        if (expr.* != .variable) continue;
                        const name = expr.variable;
                        const last = std.mem.lastIndexOfScalar(u8, name, '.');
                        if (eq(if (last) |i| name[i + 1 ..] else name, key.name)) break c.name;
                    } else break;
                    try kept.append(a, .{ .name = mapped, .desc = key.desc });
                }
                out.recordSort(kept.items, false, false);
            }
        }
        return;
    }

    // ORDER expressions see output names before source names. Substitute
    // only once, so "select -x as x ... order by abs(x)" cannot recurse.
    fn expandAliases(self: *Plan, e: *const Expr) Allocator.Error!*const Expr {
        const copy = try self.a.create(Expr);
        copy.* = e.*;
        switch (copy.*) {
            .variable => |name| if (self.out.indexOf(name)) |i| return self.fields.items[i],
            .unary => |*u| u.operand = try self.expandAliases(u.operand),
            .binary => |*b| {
                b.lhs = try self.expandAliases(b.lhs);
                b.rhs = try self.expandAliases(b.rhs);
            },
            .call => |*call| {
                const args = try self.a.dupe(Expr, call.args);
                for (args) |*arg| arg.* = (try self.expandAliases(arg)).*;
                call.args = args;
            },
            else => {},
        }
        return copy;
    }

    fn orderColumn(self: *Plan, term: anytype) !usize {
        const n = self.out.columns.items.len;
        if (term.idx) |pos| return if (pos < n) pos else error.Ineligible;
        const expr = if (term.case_toks) |tokens|
            try self.expandAliases(try self.resultExpr(try Select.fullCase(self.a, tokens)))
        else if (term.expr_toks) |tokens|
            try self.expandAliases(try self.resultExpr(tokens))
        else blk: {
            if (term.col.len == 0) return error.Ineligible;
            if (self.out.indexOf(term.col)) |pos| return pos;
            // A qualified source reference must not resolve to a
            // different computed expression with the same bare name.
            for (self.fields.items[0..n], 0..) |field, pos| {
                if (field.* != .variable) continue;
                if (eq(field.variable, term.col)) return pos;
                if (self.sides.len == 1) {
                    const dot = std.mem.lastIndexOfScalar(u8, term.col, '.');
                    if (dot) |i| if (!eq(term.col[0..i], self.sides[0].qualifier)) return error.Ineligible;
                    const bare = if (dot) |i| term.col[i + 1 ..] else term.col;
                    const offset = if (std.mem.lastIndexOfScalar(u8, field.variable, '.')) |i| i + 1 else 0;
                    if (eq(field.variable[offset..], bare)) return pos;
                }
            }
            const ref = try self.a.create(Expr);
            ref.* = .{ .variable = term.col };
            self.note_hidden = true;
            break :blk ref;
        };
        const c = try self.describe(expr);
        if (c.type == .char and ((c.len orelse 0) == 0 or c.len.? > sas.pdv.max_char_len)) return error.Ineligible;
        try self.hidden.append(self.a, c);
        try self.fields.append(self.a, expr);
        return self.fields.items.len - 1;
    }

    fn bindOrder(self: *Plan, request: Select) !void {
        if (!self.distinct and request.q.order.len == 0) return;
        const n = self.out.columns.items.len;
        var keys: std.ArrayList(SortKey) = .empty;
        var sorted: std.ArrayList(sas.dataset.SortedKey) = .empty;
        var visible = true;
        for (request.q.order) |term| {
            const pos = try self.orderColumn(term);
            for (keys.items) |k| {
                if (k.col == pos) break;
            } else {
                try keys.append(self.a, .{ .col = pos, .desc = term.desc });
                if (pos >= n) visible = false;
                if (visible) try sorted.append(self.a, .{ .name = self.out.columns.items[pos].name, .desc = term.desc });
            }
        }
        // SAS DISTINCT compares the full tuple including hidden ORDER
        // values. Append unmentioned output columns as ascending tie
        // breakers so one sort can also eliminate adjacent duplicates.
        if (self.distinct) {
            if (self.hidden.items.len != 0) self.note_hidden = true;
            for (0..n) |i| {
                for (keys.items) |k| {
                    if (k.col == i) break;
                } else try keys.append(self.a, .{ .col = i });
            }
        }
        self.keys = keys.items;
        if (!self.distinct) self.out.recordSort(sorted.items, false, false);
    }

    fn fieldColumn(self: *Plan, i: usize) Column {
        const cols = self.out.columns.items;
        return if (i < cols.len) cols[i] else self.hidden.items[i - cols.len];
    }

    fn findLookup(self: *Plan, e: *const Expr) void {
        var lookup = Lookup{};
        lookup.collect(self, e);
        // A range changes encounter order inside each equality key.
        // Keep order-dependent reductions on the stable path unless
        // we can prove below that all partial sums are exact.
        if (lookup.range != null) if (self.group) |group| {
            for (group.bindings.items) |b| {
                if (b != .summary or (b.summary.stat != .sum and b.summary.stat != .mean)) continue;
                const measure = group.measures.items[b.summary.measure];
                if (!lookup.exact or self.sides.len != 1 or self.probes.len != 0 or group.terms.len != 0 or
                    group.having != null or group.bindings.items.len != 1 or measure.source == null)
                    lookup.range = null;
                break;
            }
        };
        if (lookup.width() == 0) return;
        if (lookup.equality) |key| self.sides[0].moveKey(key.col, 0);
        if (lookup.range) |col| self.sides[0].moveKey(col, lookup.width() - 1);
        self.lookup = lookup;
    }

    /// A simple SELECT of source columns has no row-dependent work,
    /// diagnostics, or ordering to repeat. Compare positions, including
    /// duplicates. Aliases and labels belong to the individual descriptors.
    pub fn sameProjection(self: *Plan, other: *Plan) bool {
        for ([_]*Plan{ self, other }) |p| {
            if (p.compound != null or p.sides.len != 1 or p.params.items.len != 0 or
                p.probes.len != 0 or p.predicate != null or p.row_having != null or
                p.group != null or p.distinct or p.keys.len != 0 or p.calculated.items.len != 0)
                return false;
        }
        if (self.fields.items.len != other.fields.items.len) return false;
        for (self.fields.items, other.fields.items, self.out.columns.items, other.out.columns.items) |x, y, a, b| {
            if (x.* != .variable or y.* != .variable or a.type != b.type or a.len != b.len) return false;
            const left = self.resolve(x.variable) catch return false;
            const right = other.resolve(y.variable) catch return false;
            if (left.col != right.col) return false;
        }
        return true;
    }

    pub fn execute(self: *Plan, budget: *Budget, io: std.Io, d: *sas.diag.Diagnostics, sources: []const batch.Source, target: sas.engine.output.Target) anyerror!Metrics {
        var prepared = try Prepared.open(self, budget, io, sources);
        defer prepared.deinit();
        var file = try sas.engine.output.Writer.open(budget, io, target, self.out);
        defer file.deinit(io);
        var writer = Writer{ .file = &file, .width = file.width };
        const stats = try prepared.run(d, &writer);
        try file.finish(false);
        return stats;
    }
};

// Only compare live sources within one bound statement. A libref cannot
// change there. Check both open files as well as their two-level names so
// replacement during binding cannot join two versions of the same member.
pub fn sameInput(left: batch.Source, right: batch.Source) bool {
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .work => |ds| ds == right.work,
        .memory => |ds| ds == right.memory,
        .staged => |s| s.ds == right.staged.ds and s.raw.ptr == right.staged.raw.ptr and s.raw.len == right.staged.raw.len,
        .native => |x| blk: {
            const y = right.native;
            if (!eq(x.dataset().name, y.dataset().name) or x.declaredRowCount() != y.declaredRowCount()) return false;
            const a = x.file.stat(x.io) catch return false;
            const b = y.file.stat(y.io) catch return false;
            break :blk a.kind == .file and b.kind == .file and a.inode != 0 and a.inode == b.inode and
                a.size == b.size and a.mtime.nanoseconds == b.mtime.nanoseconds and a.ctime.nanoseconds == b.ctime.nanoseconds;
        },
        .xpt => false,
    };
}

pub const Prepared = struct {
    plan: *Plan,
    stages: []Stage,
    sources: []const batch.Source,
    // IN-list recognition also caches non-optimizable AND/OR nodes.
    // Keep one cache per prepared plan, including its group evaluator.
    state: std.heap.ArenaAllocator,
    in_sets: @FieldType(sas.eval.Evaluator, "in_sets") = .empty,
    group_sets: @FieldType(sas.eval.Evaluator, "in_sets") = .empty,
    started: bool = false,
    range_stat: ?sas.engine.aggregate.Stat = null,
    summary: sas.engine.join.RangeSummary = .{},
    shortcuts: usize = 0,
    budget: *Budget,
    io: std.Io,

    pub fn deinit(self: *Prepared) void {
        self.state.deinit();
        self.summary.deinit(self.budget.allocator());
        const a = self.budget.allocator();
        deinitStages(self.stages, a);
        a.free(self.stages);
    }

    fn deinitStages(stages: []Stage, a: Allocator) void {
        var i = stages.len;
        while (i > 0) {
            i -= 1;
            stages[i].deinit(a);
        }
    }

    pub fn open(self: *Plan, budget: *Budget, io: std.Io, sources: []const batch.Source) !Prepared {
        if (self.params.items.len != 0) {
            for (self.sides) |side| {
                if (side.keep_right) break;
            } else {
                if (self.predicate) |e| self.findLookup(e);
            }
        }
        const a = budget.allocator();
        const stages = try a.alloc(Stage, self.sides.len);
        errdefer a.free(stages);
        @memset(stages, .{});
        errdefer deinitStages(stages, a);
        // Build one index at a time. All builds finish before the result
        // sort requests workspace from the same budget.
        for (stages, self.sides, sources, 0..) |*stage, side, source, i| {
            stage.p = try side.projection(a, source);
            stage.cells = try a.alloc(Value, side.cols.items.len);
            if (i == 0 and self.lookup == null) continue;
            if (!side.scan_join) {
                const n = if (i == 0) self.lookup.?.width() else side.slots.len;
                stage.keys = try a.alloc(Value, n);
                // Only right sides share a raw, sorted projection. A base
                // lookup may be discarded if an exact range sum is unsafe.
                var j: usize = 1;
                while (j < i) : (j += 1) {
                    const prev = &stages[j];
                    if (prev.index) |*idx| {
                        if (idx.keys != n or idx.spool.width > budget.limit -| budget.used or
                            !std.mem.eql(usize, prev.p.?.columns, stage.p.?.columns) or
                            !sameInput(sources[j], source)) continue;
                        stage.index = try idx.reader(budget, stage.p.?.schema);
                        break;
                    }
                } else stage.index = try sas.engine.join.Index.build(budget, io, source, stage.p.?, n);
            }
            if (side.keep_right) stage.matches = try sas.engine.join.Matches.init(budget, io, source.count().?);
        }
        var summary = sas.engine.join.RangeSummary{};
        errdefer summary.deinit(a);
        var stat: ?sas.engine.aggregate.Stat = null;
        if (self.lookup) |lookup| {
            if (self.group) |group| {
                if (lookup.range != null and lookup.exact and self.sides.len == 1 and
                    self.probes.len == 0 and group.terms.len == 0 and group.having == null and
                    group.bindings.items.len == 1 and group.bindings.items[0] == .summary)
                {
                    const b = group.bindings.items[0].summary;
                    if (b.stat == .frequency) {
                        stat = b.stat;
                    } else if (group.measures.items[b.measure].source) |src| {
                        if (!group.measures.items[b.measure].character) {
                            const pos = std.mem.indexOfScalar(usize, self.sides[0].cols.items, src.col).?;
                            if (try sas.engine.join.RangeSummary.build(&stages[0].index.?, budget, pos, b.stat)) |tree| {
                                summary = tree;
                                stat = b.stat;
                            } else {
                                // Preserve input order for an inexact floating-point sum.
                                stages[0].index.?.deinit();
                                stages[0].index = null;
                                self.lookup = null;
                            }
                        }
                    }
                }
            }
        }
        for (stages, sources) |*stage, source| {
            if (stage.index == null or stage.matches != null) {
                stage.scan = try batch.Scan.open(budget, source, stage.p.?, .all, 1024);
                stage.rows = .{ .scan = &stage.scan.? };
            }
        }
        return .{ .plan = self, .range_stat = stat, .summary = summary, .stages = stages, .sources = sources, .budget = budget, .io = io, .state = std.heap.ArenaAllocator.init(a) };
    }

    // A set operation has its own parameter slots, but no table scope.
    // Stage only the dependent arms for this invocation and reuse every
    // fixed arm, reader and index. Output goes directly to the parent.
    fn runSet(self: *Prepared, d: *sas.diag.Diagnostics, writer: *Writer) anyerror!Metrics {
        const set = &self.plan.compound.?;
        var local = [_]sas.engine.work.Spool{ .{}, .{} };
        defer for (&local) |*spool| spool.deinit();
        var spools: [2]*sas.engine.work.Spool = undefined;
        var writes: u64 = 0;
        for (set.arms, &spools, &local) |arm, *dst, *tmp| switch (arm) {
            .fixed => |sealed| dst.* = sealed,
            .dynamic => |child| {
                for (child.plan.params.items) |param|
                    child.plan.pdv.vars.items[param.slot].value = self.plan.pdv.vars.items[param.outer].value;
                var file = try sas.engine.output.Writer.open(self.budget, self.io, .{ .work = tmp }, child.plan.out);
                defer file.deinit(self.io);
                var sink = Writer{ .file = &file, .width = file.width };
                const stats = try child.run(d, &sink);
                try tmp.finishWrites();
                writes += tmp.written + stats.order_write + stats.staged_bytes + stats.distinct_write + stats.remerge_write;
                if (stats.group) |g| writes += g.spill_write;
                dst.* = tmp;
            },
        };
        var result = try set.op.combine(self.budget, self.io, spools, writer);
        result.staged_bytes += writes;
        return result;
    }

    pub fn run(prepared: *Prepared, d: *sas.diag.Diagnostics, writer: *Writer) anyerror!Metrics {
        const self = prepared.plan;
        if (self.compound != null) return prepared.runSet(d, writer);
        const stages = prepared.stages;
        const sources = prepared.sources;
        const budget = prepared.budget;
        const io = prepared.io;
        const a = budget.allocator();
        for (stages) |*stage| {
            stage.reset();
            // A different outer parameter can change ON matches.
            if (self.params.items.len != 0) {
                if (stage.matches) |*bits| try bits.clear(stage.scan.?.source.count().?);
            }
        }
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var rows = QueryRows{
            .plan = self,
            .stages = stages,
            .scratch = &scratch,
            .prepared = prepared,
            .ev = .{ .arena = scratch.allocator(), .state_arena = prepared.state.allocator(), .in_sets = prepared.in_sets, .pdv = &self.pdv, .diags = d, .call_fn = &sas.functions.dispatch },
        };
        defer prepared.in_sets = rows.ev.in_sets;
        defer prepared.started = true;
        if (self.note_hidden and !prepared.started) try Select.hiddenOrderMessage(d, self.distinct);
        if (writer.width != sas.engine.work.rowWidth(self.out)) return error.SchemaMismatch;
        if (self.lookup) |lookup| try lookup.position(&stages[0], &rows.ev);
        if (prepared.range_stat) |stat| {
            const stage = &stages[0];
            const x: f64 = if (stat == .frequency)
                @floatFromInt(stage.stop.? - stage.start)
            else
                (try prepared.summary.reduce(&stage.index.?, stage.start, stage.stop.?)).sqlValue(stat);
            var value: [8]u8 = undefined;
            ct.writeF64(&value, x);
            try writer.writeRawRow(&value);
            prepared.shortcuts += 1;
            return .{ .output = 1 };
        }
        var stats = Metrics{};
        if (self.group) |group| {
            rows.diagnostic_start = d.list.items.len;
            try group.execute(budget, io, d, &rows, writer, &stats, if (sources.len == 1) sources[0].count() else null);
        } else if (self.keys.len == 0) {
            const raw = try a.alloc(u8, writer.width);
            defer a.free(raw);
            while (try rows.nextRawInto(raw)) try writer.writeRawRow(raw);
        } else {
            const schema = try a.alloc(ct.ColSpec, self.fields.items.len);
            defer a.free(schema);
            for (0..self.fields.items.len) |i| {
                const c = self.fieldColumn(i);
                schema[i] = if (c.type == .num) ct.ColSpec.num(c.name) else ct.ColSpec.char(c.name, c.len.?);
            }
            const count = if (sources.len == 1) sources[0].count() else null;
            var sink = ResultSink{ .writer = writer };
            stats.record(try order.executeRows(budget, io, schema, count, &rows, &sink, .{ .keys = self.keys, .nodupkey = self.distinct }));
        }
        if (d.hasStepErrors()) return error.ExecError;
        if (stages[0].scan) |scan| {
            stats.rows = scan.rows;
            stats.batches = scan.batches;
            if (rows.matched != self.range.last and stats.rows != sources[0].count()) return error.IncompleteRead;
        }
        stats.output = writer.rows_written;
        if (stats.group) |group| {
            if (group.selected != rows.emitted or stats.output + stats.duplicates != stats.having_rows) return error.IncompleteRead;
        } else if (stats.output + stats.duplicates != rows.emitted) return error.IncompleteRead;
        for (stages) |*stage| {
            const idx = if (stage.index) |*index| index else continue;
            if (idx.shared) stats.join.reused_indexes += 1;
            const m = idx.stats;
            stats.join.rows += m.rows;
            stats.join.runs += m.runs;
            stats.join.sort_write += m.sort_write;
            stats.join.sort_read += m.sort_read;
            stats.join.index_write += m.index_write;
            stats.join.index_read += m.index_read;
            stats.join.reused_work = stats.join.reused_work or m.reused_work;
        }
        return stats;
    }
};

const Stage = struct {
    p: ?batch.Projection = null,
    cells: []Value = &.{},
    keys: []Value = &.{},
    index: ?sas.engine.join.Index = null,
    matches: ?sas.engine.join.Matches = null,
    scan: ?batch.Scan = null,
    rows: batch.Rows = undefined,
    matched: bool = false,
    pos: usize = 0,
    start: usize = 0,
    stop: ?usize = null,

    fn reset(self: *Stage) void {
        if (self.scan != null) self.rows.rewind();
        if (self.index) |*idx| idx.cursor = self.start;
        self.matched = false;
        self.pos = 0;
    }

    fn deinit(self: *Stage, a: Allocator) void {
        if (self.scan) |*scan| scan.batch.deinit();
        if (self.matches) |*bits| bits.deinit();
        if (self.index) |*idx| idx.deinit();
        if (self.p) |p| a.free(p.schema);
        a.free(self.keys);
        a.free(self.cells);
    }
};

// Walk the join chain depth first. Each index page stays borrowed until
// every downstream match has been consumed. No intermediate join table
// is stored, even for many-to-many joins.
pub const Field = struct { expr: *const Expr, column: Column };

pub const QueryRows = struct {
    // Additional passes project only the keys and fields they consume.
    extra: ?[]const Field = null,
    prepared: *Prepared,
    plan: *Plan,
    stages: []Stage,
    scratch: *std.heap.ArenaAllocator,
    ev: sas.eval.Evaluator,
    base: usize = 0,
    depth: usize = 0,
    pending: bool = false,
    matched: usize = 0,
    emitted: usize = 0,
    diagnostic_start: usize = 0,

    fn advanceBase(self: *QueryRows) !bool {
        const stage = &self.stages[self.base];
        if (stage.scan == null) {
            if (stage.stop) |end| {
                if (!try stage.index.?.nextUntil(end, stage.cells)) return false;
            } else if (!try stage.index.?.next(stage.keys, stage.cells)) return false;
            self.plan.sides[0].load(&self.plan.pdv, stage.cells);
            return true;
        }
        while (try stage.rows.nextValues(stage.cells)) {
            stage.pos += 1;
            if (stage.matches) |*bits| {
                var pos = stage.pos - 1;
                if (stage.index) |*idx| {
                    try idx.seek(stage.cells);
                    if (idx.cursor >= idx.stats.rows) return error.IncompleteRead;
                    pos = idx.cursor;
                }
                if (try bits.contains(pos)) continue;
            }
            self.plan.sides[self.base].load(&self.plan.pdv, stage.cells);
            return true;
        }
        if (stage.scan.?.rows != stage.scan.?.source.count()) return error.IncompleteRead;
        return false;
    }

    // An ON probe sees both candidate rows before any match is marked.
    // Do not run it against the synthetic missing side of an outer join.
    fn acceptsJoin(self: *QueryRows, on: *const Expr) !bool {
        _ = self.scratch.reset(.retain_capacity);
        for (self.plan.probes) |*probe| {
            if (probe.on_side == self.depth) try probe.apply(&self.ev);
        }
        return (try self.ev.eval(on)).whereTruthy();
    }

    fn candidate(self: *QueryRows) !bool {
        const pdv = &self.plan.pdv;
        while (self.base < self.stages.len) {
            const stage = &self.stages[self.depth];
            const side = self.plan.sides[self.depth];
            if (self.depth == self.base) {
                if (!try self.advanceBase()) {
                    // After draining a left prefix, replay unmatched RIGHT
                    // or FULL rows as the new base for the remaining joins.
                    self.base += 1;
                    while (self.base < self.stages.len and self.stages[self.base].matches == null) self.base += 1;
                    self.depth = self.base;
                    if (self.base < self.stages.len) self.stages[self.base].reset();
                    for (self.plan.sides[0..self.base]) |prev| prev.load(pdv, null);
                    continue;
                }
            } else if (side.scan_join) {
                while (try stage.rows.nextValues(stage.cells)) {
                    stage.pos += 1;
                    side.load(pdv, stage.cells);
                    if (side.condition) |on| if (!try self.acceptsJoin(on)) continue;
                    if (stage.matches) |*bits| try bits.mark(stage.pos - 1);
                    stage.matched = true;
                    break;
                } else {
                    if (stage.matched or !side.keep_left) {
                        self.depth -= 1;
                        continue;
                    }
                    stage.matched = true;
                    side.load(pdv, null);
                }
            } else if (try stage.index.?.next(stage.keys, stage.cells)) {
                side.load(pdv, stage.cells);
                if (side.condition) |on| if (!try self.acceptsJoin(on)) continue;
                if (!stage.matched) {
                    if (stage.matches) |*bits| try bits.mark(stage.index.?.cursor - 1);
                }
                stage.matched = true;
            } else if (!stage.matched and side.keep_left) {
                stage.matched = true;
                side.load(pdv, null);
            } else {
                self.depth -= 1;
                continue;
            }
            if (self.depth + 1 == self.stages.len) return true;
            self.depth += 1;
            const next = &self.stages[self.depth];
            if (next.index == null) {
                next.reset();
                continue;
            }
            for (next.keys, self.plan.sides[self.depth].slots) |*key, slot| key.* = pdv.vars.items[slot].value;
            try next.index.?.seek(next.keys);
            next.matched = false;
        }
        return false;
    }

    // Hash pressure replays the deterministic ON/WHERE pipeline. A
    // previously marked right key is still a match on the second pass.
    pub fn rewind(self: *QueryRows) void {
        // Replay regenerates the same notes. Keep earlier step messages,
        // including any errors, and never retract an already printed line.
        const d = self.ev.diags;
        if (d.taken <= self.diagnostic_start) {
            for (d.list.items[self.diagnostic_start..]) |msg| {
                if (msg.severity != .note) break;
            } else d.list.shrinkRetainingCapacity(self.diagnostic_start);
        }
        self.base = 0;
        self.depth = 0;
        self.pending = false;
        self.matched = 0;
        self.emitted = 0;
        for (self.stages) |*stage| stage.reset();
    }

    pub fn finishIfExhausted(self: *QueryRows) !bool {
        if (self.pending) return false;
        while (self.matched < self.plan.range.last and try self.candidate()) {
            _ = self.scratch.reset(.retain_capacity);
            for (self.plan.probes) |*probe| if (probe.filter) try probe.apply(&self.ev);
            if (self.plan.calc_where) try self.plan.evaluateAliases(&self.ev);
            if (self.plan.predicate) |where| if (!(try self.ev.eval(where)).whereTruthy()) continue;
            if (!self.plan.range.accept(&self.matched)) continue;
            for (self.plan.probes) |*probe| if (!probe.filter and !probe.late and probe.on_side == null) try probe.apply(&self.ev);
            if (!self.plan.calc_where and self.plan.calculated.items.len != 0) try self.plan.evaluateAliases(&self.ev);
            if (self.plan.row_having) |h| if (!(try self.ev.eval(h)).truthy()) continue;
            self.pending = true;
            return false;
        }
        return true;
    }

    pub fn nextRawInto(self: *QueryRows, raw: []u8) !bool {
        if (try self.finishIfExhausted()) return false;
        self.pending = false;
        var offset: usize = 0;
        const keys = if (self.plan.group) |g| g.keys.len else 0;
        const n = if (self.extra) |fields| keys + fields.len else self.plan.fields.items.len;
        for (0..n) |i| {
            const extra = self.extra != null and i >= keys;
            const e = if (extra) self.extra.?[i - keys].expr else self.plan.fields.items[i];
            const c = if (extra) self.extra.?[i - keys].column else if (self.plan.group) |g| g.inputs.items[i] else self.plan.fieldColumn(i);
            var value = try self.ev.eval(e);
            if (self.plan.group) |g| {
                if (!extra and i >= g.keys.len and value == .str) {
                    // Character COUNT and NMISS need just a presence flag.
                    value = if (ct.trimTrailingSpaces(value.str).len == 0) Value.missing else .{ .num = 1 };
                }
            }
            if (c.type == .num) {
                if (value != .num) return error.SchemaMismatch;
                ct.writeF64(raw[offset..], sas.pdv.Pdv.storedValue(value, c.len).num);
                offset += 8;
            } else {
                const width = c.len.?;
                if (value != .str or value.str.len > width) return error.SchemaMismatch;
                ct.writeCharPadded(raw[offset..][0..width], value.str);
                offset += width;
            }
        }
        self.emitted += 1;
        return true;
    }
};

pub const ResultSink = struct {
    writer: *Writer,

    pub fn appendRawRow(self: *ResultSink, row: []const u8) !void {
        try self.writer.writeRawRow(row[0..self.writer.width]);
    }
};
