//! Bind GROUP BY to the shared row pipeline. The input evaluator sees
//! joined columns. A separate evaluator sees only group keys and completed
//! summaries unless a detail reference explicitly requests remerging.
const std = @import("std");
const sas = @import("sas");
const rules = @import("engine/expression_rules.zig");
const query = @import("sql_plan.zig");
const agg = sas.engine.aggregate;
const ct = sas.engine.column_table;
const work = sas.engine.work;
const Select = sas.sql.StreamSelect;
const Dataset = sas.dataset.Dataset;
const Column = sas.dataset.Column;
const Token = sas.lexer.Token;
const Expr = sas.ast.Expr;
const Value = sas.Value;
const SortKey = sas.engine.external_sort.SortKey;
const Writer = query.Writer;
const Allocator = std.mem.Allocator;
const eq = std.ascii.eqlIgnoreCase;

fn keyword(t: Token, name: []const u8) bool {
    return t.tag == .name and eq(t.text, name);
}

fn sameTokens(a: []const Token, b: []const Token) bool {
    if (a.len != b.len) return false;
    for (a, b) |l, r| {
        if (l.tag != r.tag) return false;
        if (l.tag == .name) {
            if (!eq(l.text, r.text)) return false;
        } else if (!std.mem.eql(u8, l.text, r.text)) return false;
    }
    return true;
}

fn spec(c: Column) ct.ColSpec {
    return if (c.type == .char) ct.ColSpec.char(c.name, c.len.?) else ct.ColSpec.num(c.name);
}

const Binding = union(enum) {
    key: usize,
    detail: usize,
    unique: struct { index: usize, stat: DistinctStat },
    computed: []const Token,
    constant: struct { slot: usize, column: Column },
    summary: struct { measure: usize, stat: agg.Stat },
};

const Measure = struct {
    source: ?query.Plan.SourceColumn = null,
    span: ?[]const Token = null,
    character: bool,
};

pub const Group = struct {
    a: Allocator,
    out: *Dataset,
    terms: []const []const Token,
    keys: []SortKey,
    inputs: std.ArrayList(Column) = .empty,
    measures: std.ArrayList(Measure) = .empty,
    details: std.ArrayList(query.Field) = .empty,
    unique: std.ArrayList(query.Field) = .empty,
    plan: *query.Plan,
    has_late: bool = false,
    late: std.ArrayList(struct { src: usize, dst: usize }) = .empty,
    expressions: std.ArrayList(struct { slot: usize, expr: *const Expr }) = .empty,
    pdv: sas.pdv.Pdv,
    bindings: std.ArrayList(Binding) = .empty,
    having: ?*const Expr = null,
    order: []const SortKey = &.{},
    distinct: bool = false,

    fn column(self: *Group, binding: Binding) Column {
        return switch (binding) {
            .key => |i| self.inputs.items[i],
            .detail => |i| self.details.items[i].column,
            .constant => |c| c.column,
            .summary, .unique, .computed => Column{ .type = .num, .name = "" },
        };
    }

    fn slot(self: *Group, name: []const u8, binding: Binding) !void {
        const c = self.column(binding);
        const index = try self.pdv.define(name, c.type);
        if (index != self.bindings.items.len) return error.Ineligible;
        self.pdv.vars.items[index].len = c.len orelse 0;
        try self.bindings.append(self.a, binding);
    }

    fn keyIndex(self: *Group, plan: *query.Plan, name: []const u8) !usize {
        const ref = try plan.resolve(name);
        for (self.terms, 0..) |term, i| {
            if (term.len == 1 and term[0].tag == .name and std.meta.eql(ref, try plan.resolve(term[0].text))) return i;
        }
        return error.Ineligible;
    }

    fn variable(self: *Group, plan: *query.Plan, name: []const u8) !Binding {
        for (plan.probes) |*probe| {
            if (!eq(probe.name, name)) continue;
            if (!probe.late and (probe.outer.len != 0 or probe.operand_span != null or probe.dependent != null)) {
                probe.late = true;
                self.has_late = true;
            }
            return .{ .constant = .{ .slot = probe.slot, .column = probe.column() } };
        }
        const key = self.keyIndex(plan, name) catch {
            const e = try self.a.create(Expr);
            e.* = .{ .variable = name };
            const c = try plan.describe(e);
            for (plan.params.items) |param| {
                if (eq(plan.pdv.vars.items[param.slot].name, name))
                    return .{ .constant = .{ .slot = param.slot, .column = c } };
            }
            for (self.details.items, 0..) |field, i| {
                if (eq(field.expr.variable, name)) return .{ .detail = i };
            }
            try self.details.append(self.a, .{ .expr = e, .column = c });
            return .{ .detail = self.details.items.len - 1 };
        };
        return .{ .key = key };
    }

    // Capture group keys or detail fields before running a correlated
    // result expression. The scan PDV may already hold a different row.
    fn saveSlot(self: *Group, plan: *query.Plan, pos: usize) anyerror!void {
        for (self.late.items) |v| if (v.dst == pos) return;
        const name = plan.pdv.vars.items[pos].name;
        if (name[0] == 1) return error.Ineligible;
        const binding = try self.variable(plan, name);
        const src = self.bindings.items.len;
        try self.slot(try std.fmt.allocPrint(self.a, "\x01keyslot{d}", .{src}), binding);
        try self.late.append(self.a, .{ .src = src, .dst = pos });
    }

    // Reuse one accumulator across SELECT and HAVING and across different
    // statistics on the same input, e.g. SUM(a.x), AVG(a.x), COUNT(a.x).
    fn summary(self: *Group, plan: *query.Plan, item: anytype) !Binding {
        const f = item.agg orelse return error.Ineligible;
        if (item.agg_star) {
            if (f != .count or item.agg_distinct) return error.Ineligible;
            return .{ .summary = .{ .measure = 0, .stat = .frequency } };
        }
        if (item.agg_distinct and f != .min and f != .max) {
            const distinct_stat: DistinctStat = switch (f) {
                .count, .n => .n,
                .sum => .sum,
                .avg => .mean,
                .std => .stddev,
                .variance => .variance,
                .stderr => .stderr,
                .css => .css,
                .cv => .cv,
                .t => .t,
                else => return error.Ineligible,
            };
            const expr = if (item.col) |name| blk: {
                const v = try self.a.create(Expr);
                v.* = .{ .variable = name };
                break :blk v;
            } else blk: {
                const span = item.agg_arg orelse return error.Ineligible;
                if (Select.hasSummary(span)) return error.Ineligible;
                break :blk try Select.expression(self.a, span) orelse return error.Ineligible;
            };
            const c = try plan.describe(expr);
            if (c.type == .char and (distinct_stat != .n or (c.len orelse 0) == 0)) return error.Ineligible;
            if (expr.* == .variable) for (self.unique.items, 0..) |field, i| {
                if (field.expr.* == .variable and eq(field.expr.variable, expr.variable)) return .{ .unique = .{ .index = i, .stat = distinct_stat } };
            };
            try self.unique.append(self.a, .{ .expr = expr, .column = c });
            return .{ .unique = .{ .index = self.unique.items.len - 1, .stat = distinct_stat } };
        }
        const stat: agg.Stat = switch (f) {
            .count, .n => .n,
            .nmiss => .nmiss,
            .avg => .mean,
            .min => .min,
            .max => .max,
            .sum => .sum,
            else => return error.Ineligible,
        };
        const source = if (item.col) |name| try plan.resolve(name) else null;
        const index = for (self.measures.items, 0..) |m, i| {
            if (source != null and std.meta.eql(source, m.source)) break i;
            if (item.agg_arg) |tokens| if (m.span != null and sameTokens(m.span.?, tokens)) break i;
        } else blk: {
            const expr = if (item.col) |name| col: {
                const ref = try self.a.create(Expr);
                ref.* = .{ .variable = name };
                break :col ref;
            } else arg: {
                const tokens = item.agg_arg orelse return error.Ineligible;
                if (Select.hasSummary(tokens)) return error.Ineligible;
                break :arg try Select.expression(self.a, tokens) orelse return error.Ineligible;
            };
            const desc = try plan.describe(expr);
            try self.measures.append(self.a, .{ .source = source, .span = item.agg_arg, .character = desc.type == .char });
            try self.inputs.append(self.a, .{ .name = "", .type = .num });
            try plan.fields.append(self.a, expr);
            break :blk self.measures.items.len - 1;
        };
        if (self.measures.items[index].character and stat != .n and stat != .nmiss) return error.Ineligible;
        return .{ .summary = .{ .measure = index, .stat = stat } };
    }

    fn checkHaving(self: *Group, plan: *query.Plan, e: *const Expr) anyerror!void {
        switch (e.*) {
            .num, .str, .missing => {},
            .variable => |name| {
                if (self.pdv.indexOf(name) == null) try self.slot(name, try self.variable(plan, name));
            },
            .unary => |u| try self.checkHaving(plan, u.operand),
            .binary => |b| {
                try self.checkHaving(plan, b.lhs);
                try self.checkHaving(plan, b.rhs);
            },
            .call => |call| {
                if (!eq(call.name, Select.case_name) and rules.lookup(call.name, .sql_group) == null)
                    return error.Ineligible;
                for (call.args) |*arg| try self.checkHaving(plan, arg);
            },
            else => return error.Ineligible,
        }
    }

    fn resultExpr(self: *Group, plan: *query.Plan, span: []const Token, output_slot: ?usize) !*const Expr {
        var tokens: std.ArrayList(Token) = .empty;
        var i: usize = 0;
        while (i < span.len) {
            if (keyword(span[i], "calculated")) {
                i += 1;
                if (i == span.len or span[i].tag != .name) return error.Ineligible;
                const slot_index = self.out.indexOf(span[i].text) orelse return error.Ineligible;
                if (output_slot) |pos| if (slot_index >= pos) return error.Ineligible;
            } else if (try Select.summaryAt(self.a, span, i)) |call| {
                // Private names cannot collide with source identifiers.
                const name = try std.fmt.allocPrint(self.a, "\x01agg{d}", .{self.bindings.items.len});
                try self.slot(name, try self.summary(plan, call.item));
                try tokens.append(self.a, .{ .tag = .name, .text = name });
                i = call.end;
                continue;
            } else if (output_slot != null and span[i].tag == .name and self.out.indexOf(span[i].text) != null and
                (i + 1 == span.len or span[i + 1].tag != .lparen))
            {
                // In SELECT a bare name denotes the input, even when the
                // result reuses its name, e.g. x/sum(x) as x.
                const name = try std.fmt.allocPrint(self.a, "\x01input{d}", .{self.bindings.items.len});
                try self.slot(name, try self.variable(plan, span[i].text));
                try tokens.append(self.a, .{ .tag = .name, .text = name });
                i += 1;
                continue;
            }
            try tokens.append(self.a, span[i]);
            i += 1;
        }
        const expr = try Select.expression(self.a, tokens.items) orelse return error.Ineligible;
        try self.checkHaving(plan, expr);
        return expr;
    }

    pub fn bind(plan: *query.Plan, request: Select, descriptor: *Dataset) !*Group {
        const a = plan.a;
        const q = request.q;
        const g = try a.create(Group);
        g.* = .{
            .a = a,
            .out = plan.out,
            .plan = plan,
            .pdv = sas.pdv.Pdv.init(a),
            .terms = try request.groupTerms(a),
            .keys = try a.alloc(SortKey, @max(1, q.group_exprs.len)),
            .distinct = q.distinct,
        };
        if (g.terms.len == 0) {
            // A constant key lets global summaries use the same reducers.
            const key = try a.create(Expr);
            key.* = .{ .num = 0 };
            try g.inputs.append(a, .{ .type = .num, .name = "" });
            try plan.fields.append(a, key);
            g.keys[0] = .{ .col = 0 };
        }
        for (g.terms, 0..) |term, i| {
            if (Select.hasSummary(term)) return error.Ineligible;
            const e = try Select.expression(a, term) orelse return error.Ineligible;
            var c = try plan.describe(e);
            if (c.format != null) return error.Ineligible;
            if (c.type == .char) {
                if (e.* != .variable) c.len = try Select.charWidth(a, descriptor, term) orelse return error.Ineligible;
                if ((c.len orelse 0) == 0 or c.len.? > sas.pdv.max_char_len) return error.Ineligible;
            }
            try g.inputs.append(a, c);
            try plan.fields.append(a, e);
            g.keys[i] = .{ .col = i };
        }
        if (q.star) try g.star(plan, null);
        for (q.items) |item| {
            if (item.is_star) {
                try g.star(plan, item.star_qual);
                continue;
            }
            const binding: Binding = if (item.agg != null)
                try g.summary(plan, item)
            else if (item.col) |name|
                try g.variable(plan, name)
            else if (item.expr_toks) |span| blk: {
                for (g.terms, 0..) |term, k| {
                    if (sameTokens(term, span)) break :blk .{ .key = k };
                }
                if (span.len == 1 and span[0].tag == .name) break :blk try g.variable(plan, span[0].text);
                break :blk .{ .computed = span };
            } else return error.Ineligible;
            const name = item.alias orelse if (item.agg == null and item.col != null)
                g.column(binding).name
            else
                try std.fmt.allocPrint(a, "_col{d}", .{g.bindings.items.len + 1});
            try g.output(name, binding);
        }
        // Keep the visible slots first. Resolving expressions can append
        // hidden aggregates and detail fields to the same evaluator.
        for (0..g.out.columns.items.len) |i| {
            const b = g.bindings.items[i];
            if (b != .computed) continue;
            const expr = try g.resultExpr(plan, b.computed, i);
            if (expr.* == .call and eq(expr.call.name, Select.case_name)) {
                const result = try g.caseColumn(expr);
                const col = &g.out.columns.items[i];
                col.type = result.type;
                col.len = result.len;
                g.pdv.vars.items[i].type = result.type;
                g.pdv.vars.items[i].len = result.len orelse 0;
            } else if (!numericResult(expr)) return error.Ineligible;
            try g.expressions.append(a, .{ .slot = i, .expr = expr });
        }
        if (q.having) |span| g.having = try g.resultExpr(plan, span, null);
        for (plan.probes) |*probe| {
            if (!probe.late) continue;
            for (probe.slots) |pos| try g.saveSlot(plan, pos);
            if (probe.dependent) |inner| {
                for (inner.params.items) |param| try g.saveSlot(plan, param.outer);
            }
            if (probe.operand_span) |span| {
                const expr = try g.resultExpr(plan, span, null);
                for (span) |tk| if (tk.tag == .name) {
                    if (g.out.indexOf(tk.text)) |pos| if (g.bindings.items[pos] == .computed) return error.Ineligible;
                };
                const kind = if (expr.* == .variable) g.pdv.vars.items[g.pdv.indexOf(expr.variable).?].type else if (numericResult(expr)) .num else return error.Ineligible;
                if (kind != probe.descriptor.columns.items[probe.outer.len].type) return error.Ineligible;
                probe.operand = expr;
            }
        }
        // GROUP BY without any summary is a detail-row ORDER BY in SAS.
        for (g.bindings.items) |b| {
            if (b == .summary or b == .unique) break;
        } else return error.Ineligible;
        try g.bindOrder(plan, request);
        return g;
    }

    fn caseColumn(self: *Group, expr: *const Expr) !Column {
        var result: ?Column = null;
        for (expr.call.args, 0..) |*arg, i| {
            if (i % 2 == 0 and i + 1 < expr.call.args.len) continue;
            const c: Column = if (arg.* == .str) .{ .name = "", .type = .char, .len = @max(1, arg.str.len) } else if (arg.* == .variable) self.column(self.bindings.items[self.pdv.indexOf(arg.variable).?]) else if (arg.* == .call and eq(arg.call.name, Select.case_name)) try self.caseColumn(arg) else if (numericResult(arg)) .{ .name = "", .type = .num } else return error.Ineligible;
            if (result) |*prior| {
                if (prior.type != c.type) return error.Ineligible;
                if (c.type == .char) prior.len = @max(prior.len.?, c.len.?);
            } else result = c;
        }
        return result orelse error.Ineligible;
    }

    fn numericResult(expr: *const Expr) bool {
        return switch (expr.*) {
            .num, .missing, .unary => true,
            .binary => |b| b.op != .concat,
            .call => |c| if (rules.lookup(c.name, .sql_group)) |rule| rule.result == .numeric else false,
            else => false,
        };
    }

    fn output(self: *Group, name: []const u8, binding: Binding) !void {
        if (name.len == 0 or name.len > 32 or self.out.indexOf(name) != null) return error.Ineligible;
        _ = try self.out.addColumnLike(name, self.column(binding));
        try self.slot(name, binding);
    }

    fn star(self: *Group, plan: *query.Plan, qualifier: ?[]const u8) !void {
        const before = self.bindings.items.len;
        for (plan.sides) |side| {
            if (qualifier) |q| if (!eq(q, side.qualifier)) continue;
            for (side.ds.columns.items) |c| {
                const name = if (plan.sides.len == 1) c.name else try std.fmt.allocPrint(self.a, "{s}.{s}", .{ side.qualifier, c.name });
                try self.output(c.name, try self.variable(plan, name));
            }
        }
        if (self.bindings.items.len == before) return error.Ineligible;
    }

    fn bindOrder(self: *Group, plan: *query.Plan, request: Select) !void {
        const cols = self.out.columns.items;
        const outputs = self.bindings.items[0..cols.len];
        var order: std.ArrayList(SortKey) = .empty;
        var sorted: std.ArrayList(sas.dataset.SortedKey) = .empty;
        var direct = !self.distinct;
        for (request.q.order) |term| {
            var name = term.col;
            if (term.expr_toks) |span| {
                if (span.len != 2 or !keyword(span[0], "calculated") or span[1].tag != .name) return error.Ineligible;
                name = span[1].text;
            }
            const pos = term.idx orelse self.out.indexOf(name) orelse blk: {
                const key = try self.keyIndex(plan, name);
                for (outputs, 0..) |b, i| if (b == .key and b.key == key) break :blk i;
                return error.Ineligible;
            };
            if (pos >= cols.len) return error.Ineligible;
            const binding = outputs[pos];
            const k = order.items.len;
            if (binding != .key or binding.key != k) direct = false;
            try order.append(self.a, .{ .col = pos, .desc = term.desc });
            try sorted.append(self.a, .{ .name = cols[pos].name, .desc = term.desc });
        }
        if (direct) {
            for (order.items, 0..) |key, i| self.keys[i].desc = key.desc;
            sorted.clearRetainingCapacity();
            for (self.keys, 0..) |key, k| {
                const pos = for (outputs, 0..) |b, i| {
                    if (b == .key and b.key == k) break i;
                } else break;
                try sorted.append(self.a, .{ .name = cols[pos].name, .desc = key.desc });
            }
            self.out.sorted_nodupkey = self.details.items.len == 0 and sorted.items.len == self.keys.len;
        } else {
            if (self.distinct) {
                for (0..cols.len) |pos| {
                    for (order.items) |key| {
                        if (key.col == pos) break;
                    } else try order.append(self.a, .{ .col = pos });
                }
            }
            self.order = order.items;
        }
        if (sorted.items.len != 0 and !self.distinct) self.out.sorted_by = sorted.items;
    }

    pub fn execute(self: *Group, budget: *sas.engine.Budget, io: std.Io, d: *sas.diag.Diagnostics, rows: *query.QueryRows, writer: *Writer, stats: *query.Metrics, count: ?usize) !void {
        const a = budget.allocator();
        for (self.bindings.items, self.pdv.vars.items) |b, *v| {
            if (b == .constant) v.value = rows.plan.pdv.vars.items[b.constant.slot].value;
        }
        const schema = try a.alloc(ct.ColSpec, self.inputs.items.len);
        defer a.free(schema);
        for (self.inputs.items, schema) |c, *s| s.* = spec(c);
        const key_cells = try a.alloc(Value, self.keys.len);
        defer a.free(key_cells);
        const raw = try a.alloc(u8, writer.width);
        defer a.free(raw);
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var spool = work.Spool{};
        defer spool.deinit();
        if (self.order.len != 0) try spool.init(budget, io, writer.width);
        var sink = GroupSink{
            .group = self,
            .writer = writer,
            .spool = &spool,
            .cells = key_cells,
            .raw = raw,
            .scratch = &scratch,
            .ev = .{ .arena = scratch.allocator(), .state_arena = rows.prepared.state.allocator(), .in_sets = rows.prepared.group_sets, .pdv = &self.pdv, .diags = d, .call_fn = &sas.functions.dispatch },
        };
        defer rows.prepared.group_sets = sink.ev.in_sets;
        if (self.details.items.len != 0 and !rows.prepared.started) {
            try d.note(0, "The query requires remerging summary statistics back with the original data.", .{});
            rows.diagnostic_start = d.list.items.len;
        }
        try sink.summarize(budget, io, schema, rows, stats, count);
        stats.having_rows = sink.kept;
        if (self.order.len == 0 or sink.kept == 0) return;
        // A different result ordering only needs rows surviving HAVING.
        try spool.finishWrites();
        stats.staged_bytes = spool.written;
        const output_schema = try a.alloc(ct.ColSpec, self.out.columns.items.len);
        defer a.free(output_schema);
        for (self.out.columns.items, output_schema) |c, *s| s.* = spec(c);
        var input = work.SpoolRows{ .spool = &spool };
        var result = query.ResultSink{ .writer = writer };
        stats.record(try sas.engine.order.executeRows(budget, io, output_schema, spool.rows, &input, &result, .{ .keys = self.order, .nodupkey = self.distinct }));
    }
};

const GroupSink = struct {
    group: *Group,
    writer: *Writer,
    spool: *work.Spool,
    cells: []Value,
    raw: []u8,
    scratch: *std.heap.ArenaAllocator,
    ev: sas.eval.Evaluator,
    kept: usize = 0,

    counts: []Count = &.{},
    summaries: work.Spool = .{},

    fn summarize(self: *GroupSink, budget: *sas.engine.Budget, io: std.Io, schema: []const ct.ColSpec, rows: *query.QueryRows, stats: *query.Metrics, count: ?usize) !void {
        const g = self.group;
        const a = budget.allocator();
        const keys = schema[0..g.keys.len];
        const key_width = try ct.rowByteWidth(keys);
        self.counts = try a.alloc(Count, g.unique.items.len);
        defer a.free(self.counts);
        @memset(self.counts, .{});
        defer for (self.counts) |*c| c.spool.deinit();
        defer self.summaries.deinit();

        if (g.details.items.len != 0) {
            var width = key_width;
            for (g.bindings.items) |b| {
                if (b == .summary or b == .unique) width += 8;
            }
            try self.summaries.init(budget, io, width);
        }
        // If DISTINCT is the only statistic, the last sorted stream
        // already visits every group in order. Feed it straight to emit.
        const direct = self.counts.len != 0 and for (g.bindings.items) |b| {
            if (b == .summary) break false;
        } else true;
        // Each distinct argument is an independent projection. Sorting by
        // (group, argument) avoids an unbounded per-group set or a cross
        // product between two different DISTINCT expressions.
        for (self.counts, g.unique.items, 0..) |*c, *field, i| {
            const last = direct and i + 1 == self.counts.len;
            var width: usize = 8;
            for (g.bindings.items) |b| {
                if (b == .unique and b.unique.index == i) width = @max(width, b.unique.stat.width());
            }
            if (!last) try c.spool.init(budget, io, width);
            const cols = try a.alloc(ct.ColSpec, keys.len + 1);
            defer a.free(cols);
            @memcpy(cols[0..keys.len], keys);
            cols[keys.len] = spec(field.column);
            const by = try a.alloc(SortKey, cols.len);
            defer a.free(by);
            @memcpy(by[0..keys.len], g.keys);
            by[keys.len] = .{ .col = keys.len };
            const key = try a.alloc(u8, key_width);
            defer a.free(key);
            var counter = UniqueSink{ .width = width, .keys = keys, .key = key, .result = &c.spool, .direct = if (last) self else null, .character = field.column.type == .char };
            rows.extra = g.unique.items[i..][0..1];
            const sorted = try sas.engine.order.executeRows(budget, io, cols, count, rows, &counter, .{ .keys = by, .nodupkey = true });
            try counter.flush();
            stats.distinct_write += sorted.pool.bytes_written_disk;
            rows.extra = null;
            if (last) {
                stats.group = .{ .strategy = .sorted, .selected = sorted.stats.rows_in, .groups = counter.groups, .runs = sorted.stats.runs_created };
            } else {
                try c.spool.finishWrites();
                stats.distinct_write += c.spool.written;
                c.reader = .{ .spool = &c.spool };
                rows.rewind();
            }
        }
        if (!direct) stats.group = try agg.reduce(budget, io, schema, g.keys, count, rows, self);
        for (self.counts) |*c| {
            if (c.reader == null) continue;
            if (!try c.reader.?.finishIfExhausted()) return error.IncompleteRead;
            c.spool.deinit();
        }
        if (stats.group.?.groups == 0 and g.terms.len == 0 and g.details.items.len == 0) {
            // Empty global aggregates still produce a row. GROUP BY and
            // remerging have no group or detail row to return in this case.
            const empty = try a.alloc(agg.Accumulator, @max(g.measures.items.len, 1));
            defer a.free(empty);
            @memset(empty, .{});
            try self.bindSummary(&([_]u8{0} ** 8), empty);
            try self.output();
            stats.group.?.groups = 1;
        }
        if (g.details.items.len == 0 or self.summaries.rows == 0) return;
        try self.summaries.finishWrites();
        stats.remerge_write += self.summaries.written;
        const saved = try a.alloc(u8, self.summaries.width);
        defer a.free(saved);
        const cols = try a.alloc(ct.ColSpec, keys.len + g.details.items.len);
        defer a.free(cols);
        @memcpy(cols[0..keys.len], keys);
        for (cols[keys.len..], g.details.items) |*c, field| c.* = spec(field.column);
        var details = DetailSink{ .sink = self, .keys = keys, .width = key_width, .saved = saved, .reader = .{ .spool = &self.summaries } };
        rows.rewind();
        rows.extra = g.details.items;
        if (g.terms.len == 0) {
            const row = try a.alloc(u8, try ct.rowByteWidth(cols));
            defer a.free(row);
            while (try rows.nextRawInto(row)) try details.appendRawRow(row);
        } else {
            const sorted = try sas.engine.order.executeRows(budget, io, cols, count, rows, &details, .{ .keys = g.keys });
            stats.remerge_write += sorted.pool.bytes_written_disk;
        }
        if (!try details.reader.finishIfExhausted()) return error.IncompleteRead;
    }

    fn bindSummary(self: *GroupSink, key: []const u8, state: []const agg.Accumulator) !void {
        const g = self.group;
        var offset: usize = 0;
        for (self.cells, g.inputs.items[0..self.cells.len]) |*cell, c| cell.* = unpack(key, &offset, c);
        for (g.bindings.items, g.pdv.vars.items) |binding, *v| {
            v.value = switch (binding) {
                .key => |i| self.cells[i],
                .summary => |s| .{ .num = state[s.measure].sqlValue(s.stat) },
                .unique => |u| .{ .num = self.counts[u.index].state.sqlValue(u.stat) },
                else => continue,
            };
        }
    }

    pub fn emit(self: *GroupSink, key: []const u8, state: []const agg.Accumulator) !void {
        for (self.counts) |*c| {
            const reader = if (c.reader) |*r| r else continue;
            var raw: [24]u8 = undefined;
            if (!try reader.nextRawInto(raw[0..c.spool.width])) return error.IncompleteRead;
            c.state.n = std.mem.readInt(usize, raw[0..@sizeOf(usize)], .little);
            if (c.spool.width >= 16) c.state.sum = ct.readF64(raw[8..]);
            if (c.spool.width == 24) c.state.css = ct.readF64(raw[16..]);
        }
        try self.bindSummary(key, state);
        if (self.group.details.items.len == 0) return self.output();
        // Keep one compact record per group. No detail rows are retained.
        const row = try self.summaries.reserve();
        @memcpy(row[0..key.len], key);
        var pos = key.len;
        for (self.group.bindings.items, self.group.pdv.vars.items) |b, v| {
            if (b != .summary and b != .unique) continue;
            ct.writeF64(row[pos..], v.value.num);
            pos += 8;
        }
    }

    fn output(self: *GroupSink) !void {
        const g = self.group;
        _ = self.scratch.reset(.retain_capacity);
        if (g.has_late) {
            var ev = self.ev;
            ev.pdv = &g.plan.pdv;
            for (g.late.items) |slot| ev.pdv.vars.items[slot.dst].value = g.pdv.vars.items[slot.src].value;
            for (g.plan.probes) |*probe| {
                if (!probe.late) continue;
                if (probe.operand) |operand| probe.needle = try self.ev.eval(operand);
                try probe.apply(&ev);
            }
            for (g.bindings.items, g.pdv.vars.items) |b, *v| {
                if (b == .constant) v.value = ev.pdv.vars.items[b.constant.slot].value;
            }
        }
        for (g.expressions.items) |e| g.pdv.vars.items[e.slot].value = try self.ev.eval(e.expr);
        if (g.having) |predicate| if (!(try self.ev.eval(predicate)).truthy()) return;
        try work.pack(g.out, &g.pdv, null, self.raw);
        if (g.order.len == 0) {
            try self.writer.writeRawRow(self.raw);
        } else {
            @memcpy(try self.spool.reserve(), self.raw);
        }
        self.kept += 1;
    }
};

fn unpack(row: []const u8, pos: *usize, c: Column) Value {
    const width = if (c.type == .num) 8 else c.len.?;
    const data = row[pos.*..][0..width];
    pos.* += width;
    return if (c.type == .num) .{ .num = ct.readF64(data) } else .{ .str = ct.trimTrailingSpaces(data) };
}

pub fn sameKey(keys: []const ct.ColSpec, left: []const u8, right: []const u8) bool {
    var pos: usize = 0;
    for (keys) |c| {
        const l = left[pos..][0..c.width];
        const r = right[pos..][0..c.width];
        if (c.kind == .num) {
            if (ct.cmpNumF64(ct.readF64(l), ct.readF64(r)) != .eq) return false;
        } else if (ct.cmpCharBytes(l, r, false) != .eq) return false;
        pos += c.width;
    }
    return true;
}

// Sorted unique observations use the same centered moments as CLASS.
// Only the final statistics cross the spool boundary, never the running state.
const DistinctStat = enum {
    n,
    sum,
    mean,
    stddev,
    variance,
    stderr,
    css,
    cv,
    t,

    fn width(self: DistinctStat) usize {
        return switch (self) {
            .n => 8,
            .sum, .mean => 16,
            else => 24,
        };
    }
};

const DistinctState = struct {
    n: usize = 0,
    sum: f64 = 0,
    css: f64 = 0,

    fn sqlValue(self: DistinctState, stat: DistinctStat) f64 {
        const n: f64 = @floatFromInt(self.n);
        if (stat == .n) return n;
        if (self.n == 0) return Value.missing.num;
        const mean = self.sum / n;
        const variance = if (self.n > 1) self.css / (n - 1) else std.math.nan(f64);
        const sd = @sqrt(variance);
        const se = sd / @sqrt(n);
        const result = switch (stat) {
            .n => unreachable,
            .sum => self.sum,
            .mean => mean,
            .css => self.css,
            .variance => variance,
            .stddev => sd,
            .stderr => se,
            .cv => if (mean != 0) 100 * sd / mean else return Value.missing.num,
            .t => if (se != 0) mean / se else return Value.missing.num,
        };
        return if (std.math.isFinite(result)) result else Value.missing.num;
    }
};

const Count = struct {
    spool: work.Spool = .{},
    reader: ?work.SpoolRows = null,
    state: DistinctState = .{},
};

const UniqueSink = struct {
    width: usize,
    moments: sas.stat_stream.aggregate.Moments = .{},
    keys: []const ct.ColSpec,
    key: []u8,
    result: *work.Spool,
    direct: ?*GroupSink,
    groups: usize = 0,
    character: bool,
    active: bool = false,
    state: DistinctState = .{},

    fn flush(self: *UniqueSink) !void {
        if (!self.active) return;
        self.groups += 1;
        if (self.direct) |sink| {
            sink.counts[sink.counts.len - 1].state = self.state;
            try sink.emit(self.key, &.{});
        } else {
            const raw = try self.result.reserve();
            std.mem.writeInt(usize, raw[0..@sizeOf(usize)], self.state.n, .little);
            if (raw.len >= 16) ct.writeF64(raw[8..], self.state.sum);
            if (raw.len == 24) ct.writeF64(raw[16..], self.state.css);
        }
        self.state = .{};
        self.moments = .{};
    }

    pub fn appendRawRow(self: *UniqueSink, row: []const u8) !void {
        if (!self.active or !sameKey(self.keys, self.key, row)) {
            try self.flush();
            @memcpy(self.key, row[0..self.key.len]);
            self.active = true;
        }
        // The sorter has already eliminated duplicate pairs. Missing
        // arguments preserve their group but never increase its count.
        const data = row[self.key.len..];
        if (self.character) {
            if (ct.trimTrailingSpaces(data).len != 0) self.state.n += 1;
            return;
        }
        const x = ct.readF64(data);
        if (std.math.isNan(x)) return;
        self.state.n += 1;
        if (self.width >= 16) self.state.sum += x;
        if (self.width == 24) {
            try self.moments.update(x, 1, 1);
            self.state.css = self.moments.css;
        }
    }
};

const DetailSink = struct {
    sink: *GroupSink,
    keys: []const ct.ColSpec,
    width: usize,
    saved: []u8,
    reader: work.SpoolRows,

    pub fn appendRawRow(self: *DetailSink, row: []const u8) !void {
        if (self.reader.cursor == 0 or !sameKey(self.keys, self.saved, row)) {
            if (!try self.reader.nextRawInto(self.saved) or !sameKey(self.keys, self.saved, row)) return error.IncompleteRead;
        }
        const g = self.sink.group;
        var pos: usize = 0;
        for (self.sink.cells, g.inputs.items[0..g.keys.len]) |*cell, c| cell.* = unpack(row, &pos, c);
        var summary = self.width;
        for (g.bindings.items, g.pdv.vars.items) |b, *v| {
            v.value = switch (b) {
                .key => |i| self.sink.cells[i],
                .summary, .unique => unpack(self.saved, &summary, .{ .type = .num, .name = "" }),
                .detail => |i| blk: {
                    var offset = self.width;
                    for (g.details.items[0..i]) |field| offset += spec(field.column).width;
                    break :blk unpack(row, &offset, g.details.items[i].column);
                },
                .computed, .constant => continue,
            };
        }
        try self.sink.output();
    }
};
