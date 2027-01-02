//! Bind a nested SELECT as a constant or a lookup on the parent row.
//! Simple equalities become keyed summaries. General correlations reuse
//! a prepared inner plan with a fresh set of parameters per outer row.
const std = @import("std");
const sas = @import("sas");
const query = @import("sql_plan.zig");
const ct = sas.engine.column_table;
const Select = sas.sql.StreamSelect;
const Token = sas.lexer.Token;
const Allocator = std.mem.Allocator;
const Value = sas.Value;
const batch = sas.engine.batch;
const eq = std.ascii.eqlIgnoreCase;

fn word(t: Token, s: []const u8) bool {
    return t.tag == .name and eq(t.text, s);
}

fn local(t: Token, qualifier: []const u8) bool {
    if (t.tag != .name) return false;
    const dot = std.mem.lastIndexOfScalar(u8, t.text, '.') orelse return false;
    return eq(t.text[0..dot], qualifier);
}

pub const Probe = struct {
    child: Select,
    name: []const u8,
    kind: enum { scalar, membership, exists } = .scalar,
    negate: bool = false,
    zero: bool = false,
    filter: bool = false,
    on_side: ?usize = null,
    late: bool = false,
    operand: ?*const sas.ast.Expr = null,
    operand_span: ?[]const Token = null,
    grouped_operand: bool = false,
    quant: ?Select.Quantifier = null,
    dependent: ?*query.Plan = null,
    prepared: ?query.Prepared = null,
    found: bool = false,
    needle: Value = Value.missing,
    value: Value = Value.missing,
    buffer: []u8 = &.{},
    calls: usize = 0,
    writes: u64 = 0,
    diags: *sas.diag.Diagnostics = undefined,
    outer: []const []const u8 = &.{},
    descriptor: *sas.dataset.Dataset = undefined,
    slots: []usize = &.{},
    slot: usize = undefined,
    index: ?sas.engine.join.Index = null,
    schema: []const sas.engine.column_table.ColSpec = &.{},
    keys: []Value = &.{},
    cells: []Value = &.{},

    pub fn column(self: Probe) sas.dataset.Column {
        if (self.kind != .scalar) return .{ .name = self.name, .type = .num };
        return self.descriptor.columns.items[self.outer.len];
    }

    pub fn bind(self: *Probe, plan: *query.Plan) !void {
        const cols = self.descriptor.columns.items;
        if (self.kind != .exists and cols.len != self.outer.len + 1) return error.Ineligible;
        if (cols.len < self.outer.len) return error.Ineligible;
        if (self.dependent != null and self.outer.len != 0) return error.Ineligible;
        if (self.operand_span != null and !self.grouped_operand) {
            const e = try Select.expression(plan.a, self.operand_span.?) orelse return error.Ineligible;
            self.operand = e;
            const c = try plan.describe(e);
            if (c.type != cols[self.outer.len].type) return error.Ineligible;
        }
        self.slots = try plan.a.alloc(usize, self.outer.len);
        for (self.outer, self.slots, 0..) |key, *slot, i| {
            const c = try plan.variable(key);
            if (c.type != cols[i].type) return error.Ineligible;
            slot.* = plan.pdv.indexOf(key).?;
        }
        if (self.dependent != null and sas.engine.work.rowWidth(self.descriptor) == null) return error.Ineligible;
        self.slot = try plan.pdv.define(self.name, self.column().type);
    }

    pub fn prepare(self: *Probe, budget: *sas.engine.Budget, io: std.Io, sources: []const batch.Source, d: *sas.diag.Diagnostics) !void {
        const plan = self.dependent.?;
        self.diags = d;
        self.prepared = try query.Prepared.open(plan, budget, io, sources);
        if (self.kind == .scalar and self.column().type == .char)
            self.buffer = try budget.allocator().alloc(u8, self.column().len.?);
        for (self.prepared.?.stages) |stage| {
            if (stage.index) |idx| self.writes += idx.stats.index_write + idx.stats.sort_write;
        }
    }

    pub fn deinit(self: *Probe, a: Allocator) void {
        if (self.prepared) |*prepared| prepared.deinit();
        a.free(self.buffer);
        if (self.index) |*index| index.deinit();
        a.free(self.schema);
        a.free(self.keys);
        a.free(self.cells);
    }

    fn truth(self: Probe, found: bool) Value {
        return .{ .num = if (found != self.negate) 1 else 0 };
    }

    fn absent(self: Probe) Value {
        if (self.zero) return .{ .num = 0 };
        return if (self.column().type == .char) .{ .str = "" } else Value.missing;
    }

    fn multiple(d: *sas.diag.Diagnostics) sas.diag.Error {
        return d.fail(error.ExecError, 0, "PROC SQL: subquery evaluated to more than one row (or more than one value)", .{});
    }

    pub fn open(self: *Probe, budget: *sas.engine.Budget, io: std.Io, src: batch.Source, pdv: *sas.pdv.Pdv, d: *sas.diag.Diagnostics, previous: ?*const Probe) !void {
        const count = src.count().?;
        const slot = &pdv.vars.items[self.slot].value;
        if (self.outer.len == 0 and self.kind == .exists) {
            slot.* = self.truth(count != 0);
            return;
        }
        const a = budget.allocator();
        const n = self.descriptor.columns.items.len;
        const cols = try a.alloc(usize, n);
        defer a.free(cols);
        for (cols, 0..) |*c, i| c.* = i;
        self.schema = try batch.fileSchema(a, src, cols);
        const p = batch.Projection{ .columns = cols, .schema = self.schema };
        if (self.outer.len == 0 and self.operand == null) {
            if (count > 1) return multiple(d);
            // One row always fits the child spool. Borrow it until the
            // parent has finished all passes, including any remerge.
            if (count == 0) slot.* = self.absent() else {
                if (src != .staged) return error.SchemaMismatch;
                var cell: [1]Value = undefined;
                sas.engine.work.unpack(self.descriptor, src.staged.raw, &cell);
                slot.* = cell[0];
            }
            return;
        }
        self.keys = try a.alloc(Value, self.outer.len + @as(usize, @intFromBool(self.operand != null)));
        self.cells = try a.alloc(Value, n);
        if (previous) |probe| {
            if (probe.index) |*idx| {
                if (idx.keys == self.keys.len) {
                    self.index = try idx.reader(budget, self.schema);
                    return;
                }
            }
        }
        self.index = try sas.engine.join.Index.build(budget, io, src, p, self.keys.len);
    }

    fn matches(self: *Probe, value: Value) bool {
        const ord = switch (value) {
            .num => |x| ct.cmpNumF64(self.needle.num, x),
            .str => |x| ct.cmpCharBytes(self.needle.str, x, false),
        };
        const q = self.quant orelse return ord == .eq;
        const pass = switch (q.cmp) {
            .eq => ord == .eq,
            .ne => ord != .eq,
            .gt => ord == .gt,
            .ge => ord != .lt,
            .lt => ord == .lt,
            .le => ord != .gt,
        };
        // ANY seeks a witness. ALL seeks a counterexample and negates it.
        return pass != q.all;
    }

    // Called synchronously by the inner plan. Only a scalar character
    // value needs to outlive the borrowed output row.
    pub fn accept(self: *Probe, row: []const u8) !void {
        // A sort or reduction has already consumed its input. Drain
        // its output so all spill metrics and consistency checks run.
        const direct = self.dependent.?.compound == null and self.dependent.?.group == null and self.dependent.?.keys.len == 0;
        if (self.kind == .exists) {
            self.found = true;
            if (direct) return error.ProbeSatisfied;
            return;
        }
        var cell: [1]Value = undefined;
        sas.engine.work.unpack(self.descriptor, row, &cell);
        if (self.kind == .membership) {
            self.found = self.found or self.matches(cell[0]);
            if (self.found and direct) return error.ProbeSatisfied;
            return;
        }
        if (self.found) return multiple(self.diags);
        self.found = true;
        self.value = cell[0];
        if (cell[0] == .str) {
            const dst = self.buffer[0..cell[0].str.len];
            @memcpy(dst, cell[0].str);
            self.value = .{ .str = dst };
        }
    }

    pub fn apply(self: *Probe, ev: *sas.eval.Evaluator) anyerror!void {
        const pdv = ev.pdv;
        const d = ev.diags;
        if (!self.late) if (self.operand) |e| {
            self.needle = try ev.eval(e);
        };
        if (self.prepared) |*prepared| {
            const plan = prepared.plan;
            for (plan.params.items) |param| plan.pdv.vars.items[param.slot].value = pdv.vars.items[param.outer].value;
            self.found = false;
            self.calls += 1;
            var writer = query.Writer{ .probe = self, .width = sas.engine.work.rowWidth(plan.out).? };
            if (prepared.run(d, &writer)) |stats| {
                self.writes += stats.order_write + stats.staged_bytes + stats.distinct_write + stats.remerge_write;
                if (stats.group) |g| self.writes += g.spill_write;
            } else |err| if (err != error.ProbeSatisfied) return err;
            pdv.vars.items[self.slot].value = if (self.kind != .scalar) self.truth(self.found) else if (self.found) self.value else self.absent();
            return;
        }
        const idx = if (self.index) |*i| i else return;
        if (self.quant != null) {
            const hit = idx.stats.rows != 0 and (self.matches(try idx.endpoint(false)) or self.matches(try idx.endpoint(true)));
            pdv.vars.items[self.slot].value = self.truth(hit);
            return;
        }
        for (self.slots, 0..) |slot, i| self.keys[i] = pdv.vars.items[slot].value;
        if (self.operand != null) self.keys[self.slots.len] = self.needle;
        try idx.seek(self.keys);
        const found = try idx.next(self.keys, self.cells);
        const result = &pdv.vars.items[self.slot].value;
        if (self.kind != .scalar) {
            result.* = self.truth(found);
        } else if (!found) {
            result.* = self.absent();
        } else {
            // Aggregation guarantees exactly one result per lookup key.
            // Other scalar lookups must reject duplicates. A second probe
            // can evict the page containing a borrowed character value.
            if (!self.child.grouped() and idx.cursor < idx.stats.rows) {
                const pos = idx.cursor - 1;
                if (try idx.next(self.keys, self.cells)) return multiple(d);
                idx.cursor = pos;
                if (!try idx.next(self.keys, self.cells)) return error.IncompleteRead;
            }
            result.* = self.cells[self.keys.len];
        }
    }
};

pub fn extract(a: Allocator, req: *Select) ![]Probe {
    var probes: std.ArrayList(Probe) = .empty;
    if (req.q.where) |span| req.q.where = try rewrite(a, span, &probes);
    for (probes.items) |*probe| probe.filter = true;
    const joins = try a.dupe(@TypeOf(req.q.joins[0]), req.q.joins);
    req.q.joins = joins;
    for (joins, 1..) |*join, side| {
        const start = probes.items.len;
        if (join.on) |span| join.on = try rewrite(a, span, &probes);
        for (probes.items[start..]) |*probe| probe.on_side = side;
    }
    const order = try a.dupe(@TypeOf(req.q.order[0]), req.q.order);
    req.q.order = order;
    for (order) |*term| {
        if (term.expr_toks) |span| term.expr_toks = try rewrite(a, span, &probes);
        if (term.case_toks) |span| term.case_toks = try rewrite(a, span, &probes);
    }
    for (req.q.items) |*item| {
        if (item.agg_arg) |span| item.agg_arg = try rewrite(a, span, &probes);
        if (item.expr_toks) |span| item.expr_toks = try rewrite(a, span, &probes);
    }
    if (req.q.having) |span| {
        const start = probes.items.len;
        req.q.having = try rewrite(a, span, &probes);
        for (probes.items[start..]) |*probe| probe.grouped_operand = true;
    }
    return probes.items;
}

fn rewrite(a: Allocator, span: []const Token, probes: *std.ArrayList(Probe)) ![]const Token {
    for (span) |tk| {
        if (word(tk, "select")) break;
    } else return span;
    var result: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < span.len) {
        if (span[i].tag != .lparen or i + 1 >= span.len or !word(span[i + 1], "select")) {
            try result.append(a, span[i]);
            i += 1;
            continue;
        }
        const end = Select.closeParen(span, i);
        if (end == span.len) return error.Ineligible;
        const name = try std.fmt.allocPrint(a, "\x01sub{d}", .{probes.items.len});
        var probe = Probe{
            .child = try Select.nested(a, span[i + 1 .. end], name) orelse return error.Ineligible,
            .name = name,
        };
        if (result.getLastOrNull()) |op| {
            if (word(op, "exists")) {
                _ = result.pop();
                probe.kind = .exists;
            } else if (word(op, "in") or Select.quantified(result.items) != null) {
                probe.quant = Select.quantified(result.items);
                _ = result.pop();
                if (probe.quant) |q| {
                    _ = result.pop();
                    probe.negate = q.all;
                    if ((q.cmp == .eq and !q.all) or (q.cmp == .ne and q.all)) probe.quant = null;
                }
                probe.kind = .membership;
                if (result.getLastOrNull()) |prev| if (word(prev, "not")) {
                    _ = result.pop();
                    probe.negate = true;
                };
                // Walk back to the preceding logical boundary. Keep
                // balanced functions and arithmetic together as one key.
                var start = result.items.len;
                var depth: usize = 0;
                while (start > 0) {
                    const t = result.items[start - 1];
                    if (depth == 0 and (t.tag == .lparen or t.tag == .amp or t.tag == .pipe or
                        word(t, "and") or word(t, "or") or word(t, "not") or word(t, "when") or word(t, "then") or word(t, "else"))) break;
                    if (t.tag == .rparen) depth += 1;
                    if (t.tag == .lparen) depth -= 1;
                    start -= 1;
                }
                if (start == result.items.len or depth != 0) return error.Ineligible;
                const lhs = result.items[start..];
                for (lhs) |t| {
                    switch (t.tag) {
                        .eq, .ne, .gt, .ge, .lt, .le, .caret => return error.Ineligible,
                        else => {},
                    }
                }
                probe.operand_span = try a.dupe(Token, lhs);
                result.shrinkRetainingCapacity(start);
            }
        }
        try correlate(a, &probe);
        try probes.append(a, probe);
        try result.append(a, .{ .tag = .name, .text = name });
        i = end + 1;
    }
    return result.items;
}

fn correlate(a: Allocator, probe: *Probe) !void {
    if (probe.child.compound != null or probe.quant != null) return;
    const q = &probe.child.q;
    if (probe.kind == .exists and q.star and !probe.child.grouped() and q.order.len == 0) {
        // EXISTS does not export columns. A one-cell projection also
        // handles joined inputs that have identically named fields.
        const one = try a.alloc(Token, 1);
        one[0] = .{ .tag = .number, .text = "1" };
        q.items = try a.alloc(Select.Field, 1);
        q.items[0] = .{ .expr_toks = one };
        q.star = false;
        q.distinct = false;
    }
    if (probe.kind != .exists and (q.star or q.items.len != 1 or q.items[0].is_star)) return error.Ineligible;
    var keys: std.ArrayList([]const u8) = .empty;
    var fields: std.ArrayList(Select.Field) = .empty;
    var groups: std.ArrayList([]const Token) = .empty;
    var residual: std.ArrayList(Token) = .empty;
    const qualifier = q.alias orelse q.table[(if (std.mem.lastIndexOfScalar(u8, q.table, '.')) |j| j + 1 else 0)..];
    // All other shapes keep their original query. The binder can pass
    // outer columns to it as parameters, including through nested scopes.
    if (q.group_exprs.len != 0 or q.having != null or q.order.len != 0) return;
    if (probe.child.grouped() and (probe.kind != .scalar or q.items[0].agg == null)) return;
    for (q.items) |it| {
        if (it.col) |name| if (std.mem.indexOfScalar(u8, name, '.') != null and !local(.{ .tag = .name, .text = name }, qualifier)) return;
        for (it.expr_toks orelse it.agg_arg orelse &.{}) |t| {
            if (word(t, "select") or (t.tag == .name and std.mem.indexOfScalar(u8, t.text, '.') != null and !local(t, qualifier))) return;
        }
    }
    // Only factor qualified equality conjuncts from a single inner table.
    // Leave other outer references to the parameterized plan.
    if (q.where) |span| if (q.joins.len == 0) {
        var start: usize = 0;
        var depth: usize = 0;
        var disjunction = false;
        for (0..span.len + 1) |i| {
            if (i < span.len) {
                const t = span[i];
                if (t.tag == .lparen) depth += 1;
                if (t.tag == .rparen) depth -|= 1;
                if (depth != 0) continue;
                if (word(t, "or") or word(t, "between") or t.tag == .pipe) disjunction = true;
                if (!word(t, "and")) continue;
            }
            if (start == i) return error.Ineligible;
            const term = span[start..i];
            start = i + 1;
            if (term.len == 3 and (term[1].tag == .eq or word(term[1], "eq")) and
                term[0].tag == .name and term[2].tag == .name and
                std.mem.indexOfScalar(u8, term[0].text, '.') != null and std.mem.indexOfScalar(u8, term[2].text, '.') != null and
                local(term[0], qualifier) != local(term[2], qualifier))
            {
                const j: usize = if (local(term[0], qualifier)) 0 else 2;
                try keys.append(a, term[2 - j].text);
                const alias = try std.fmt.allocPrint(a, "\x01key{d}", .{fields.items.len});
                try fields.append(a, .{ .col = term[j].text, .alias = alias });
                try groups.append(a, term[j..][0..1]);
            } else {
                if (residual.items.len != 0) try residual.append(a, .{ .tag = .name, .text = "and" });
                try residual.appendSlice(a, term);
            }
        }
        if (keys.items.len > 0) {
            if (disjunction) return;
            for (residual.items) |t| {
                if (word(t, "select") or (t.tag == .name and std.mem.indexOfScalar(u8, t.text, '.') != null and !local(t, qualifier))) return;
            }
            q.where = if (residual.items.len == 0) null else residual.items;
            if (probe.child.grouped()) {
                if (probe.kind != .scalar or q.items[0].agg == null) return error.Ineligible;
                q.group_exprs = groups.items;
                probe.zero = switch (q.items[0].agg.?) {
                    .count, .n, .nmiss => true,
                    else => false,
                };
            }
            // Bind explicit EXISTS fields too, so a misspelled column
            // cannot disappear when projecting the correlation keys.
            for (q.items, 0..) |item, i| {
                if (item.is_star) {
                    if (item.star_qual) |prefix| if (!eq(prefix, qualifier)) return error.Ineligible;
                    continue;
                }
                var field = item;
                if (probe.kind == .exists) field.alias = try std.fmt.allocPrint(a, "\x01exists{d}", .{i});
                try fields.append(a, field);
            }
            q.items = fields.items;
            q.star = false;
        }
    };
    probe.outer = keys.items;
}
