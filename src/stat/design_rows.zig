//! One complete case at a time, with the same column numbering for dense
//! and sparse consumers. Crossed effects keep observed CLASS tuples only.
const std = @import("std");
const stream = @import("stream.zig");
const Budget = @import("../engine/budget.zig").Budget;
const Index = @import("../engine/join.zig").Index;
const agg = @import("../engine/aggregate.zig");
const ct = @import("../engine/column_table.zig");
const SortKey = @import("../engine/external_sort.zig").SortKey;
const Value = @import("../value.zig").Value;
const Observation = stream.selection.Observation;

pub const Effect = struct {
    store: *stream.ClassStore,
    /// Null keeps every level. Otherwise omit this sorted rank.
    reference: ?usize = null,

    fn width(self: Effect) usize {
        return self.store.count - @as(usize, @intFromBool(self.reference != null));
    }

    fn rank(self: Effect, obs: Observation) !?usize {
        const i = try self.store.lookup(obs.cells[self.store.options.column]) orelse return error.MissingLevel;
        if (self.reference) |ref| {
            if (i == ref) return null;
            if (i > ref) return i - 1;
        }
        return i;
    }
};

/// Supply factors in bound model order (last CLASS varies fastest).
/// A repeated numeric slot represents a power. Main effects are explicit.
pub const Interaction = struct {
    numeric: []const usize = &.{},
    classes: []const Effect = &.{},
};

pub const Plan = struct {
    response: usize,
    trials: ?usize = null,
    numeric: []const usize = &.{},
    classes: []const Effect = &.{},
    interactions: []const Interaction = &.{},
    intercept: bool = true,
};

pub const Entry = struct { column: usize, value: f64 };

pub const SparseRow = struct {
    source_number: usize,
    entries: []const Entry,
    y: f64,
    trials: f64,
    frequency: f64,
    weight: f64,

    pub fn mass(self: SparseRow) f64 {
        return self.frequency * self.weight;
    }

    pub fn dot(self: SparseRow, beta: []const f64) f64 {
        var sum: @import("reg_fit.zig").Sum = .{};
        for (self.entries) |e| sum.add(e.value * beta[e.column]);
        return sum.total();
    }
};

pub const Row = struct {
    source_number: usize,
    x: []const f64,
    y: f64,
    frequency: f64,
    weight: f64,
    trials: f64,

    pub fn mass(self: Row) f64 {
        return self.frequency * self.weight;
    }
};

pub const Block = struct {
    start: usize,
    width: usize,
    cells: ?Index = null,

    /// Recover the original sorted ranks for one interaction column.
    pub fn ranks(self: *Block, term: Interaction, offset: usize, dst: []usize) !void {
        if (offset >= self.width or dst.len != term.classes.len) return error.SchemaMismatch;
        const bytes = if (self.cells) |*idx| try idx.row(offset) else null;
        for (term.classes, dst, 0..) |c, *dest, i| {
            dest.* = if (bytes) |row| @intFromFloat(ct.readF64(row[8 * i ..])) else offset;
            if (c.reference) |ref| {
                if (dest.* >= ref) dest.* += 1;
            }
        }
    }
};

fn numeric(input: *stream.Reader, slot: usize) !void {
    const columns = input.descriptor.columns.items;
    if (slot >= columns.len or columns[slot].type != .num) return error.SchemaMismatch;
}

fn validateClass(budget: *Budget, input: *stream.Reader, c: Effect) !void {
    const s = c.store;
    if (s.options.column >= input.cells.len or s.budget != budget) return error.SchemaMismatch;
    if (c.reference) |ref| if (ref >= s.count) return error.InvalidRank;
}

fn exclude(obs: Observation, slots: []const usize, classes: []const Effect) bool {
    for (slots) |i| if (obs.isMissing(i)) return true;
    for (classes) |c| {
        const o = c.store.options;
        if (o.membership.missing == .exclude and obs.isMissing(o.column)) return true;
    }
    return false;
}

pub const Reader = struct {
    input: *stream.Reader,
    plan: Plan,
    budget: *Budget,
    width: usize,
    blocks: []Block = &.{},
    entries: []Entry = &.{},
    x: []f64 = &.{},
    key: []Value = &.{},
    schema: []ct.ColSpec = &.{},

    /// All lists, CLASS stores and the input are borrowed. Build stores
    /// with the same complete-case mask as the model. Only multi-CLASS
    /// interactions require an extra pass to discover observed cells.
    pub fn open(budget: *Budget, input: *stream.Reader, plan: Plan) !Reader {
        try numeric(input, plan.response);
        if (plan.trials) |i| try numeric(input, i);
        for (plan.numeric) |i| try numeric(input, i);
        var p = try std.math.add(usize, plan.numeric.len, @intFromBool(plan.intercept));
        const capacity = try std.math.add(usize, try std.math.add(usize, p, plan.classes.len), plan.interactions.len);
        for (plan.classes) |c| {
            try validateClass(budget, input, c);
            p = try std.math.add(usize, p, c.width());
        }
        var max_keys: usize = 0;
        for (plan.interactions) |term| {
            if (term.classes.len + term.numeric.len < 2) return error.InvalidInteraction;
            for (term.numeric) |i| try numeric(input, i);
            for (term.classes, 0..) |c, i| {
                try validateClass(budget, input, c);
                for (term.classes[0..i]) |prior| if (prior.store.options.column == c.store.options.column) return error.InvalidInteraction;
            }
            if (term.classes.len > 1) max_keys = @max(max_keys, term.classes.len);
        }
        const a = budget.allocator();
        var self = Reader{ .input = input, .plan = plan, .width = p, .budget = budget };
        errdefer self.deinit();
        self.entries = try a.alloc(Entry, capacity);
        self.key = try a.alloc(Value, max_keys);
        self.schema = try a.alloc(ct.ColSpec, max_keys);
        @memset(self.schema, ct.ColSpec.num("rank"));
        self.blocks = try a.alloc(Block, plan.interactions.len);
        @memset(self.blocks, .{ .start = 0, .width = 0 });
        for (plan.interactions, self.blocks) |term, *block| {
            block.start = self.width;
            block.width = switch (term.classes.len) {
                0 => 1,
                1 => term.classes[0].width(),
                else => blk: {
                    block.cells = try self.discover(term.classes);
                    break :blk block.cells.?.spool.rows;
                },
            };
            self.width = try std.math.add(usize, self.width, block.width);
        }
        if (self.width == 0) return error.SchemaMismatch;
        return self;
    }

    pub fn deinit(self: *Reader) void {
        const a = self.budget.allocator();
        for (self.blocks) |*block| if (block.cells) |*index| index.deinit();
        a.free(self.blocks);
        a.free(self.entries);
        a.free(self.key);
        a.free(self.schema);
        a.free(self.x);
        self.* = undefined;
    }

    pub fn rewind(self: *Reader) void {
        self.input.rewind();
    }

    fn eligible(self: *Reader) !?Observation {
        const plan = self.plan;
        rows: while (try self.input.nextSelected(.{ .frequency = .truncate_positive, .weight = .positive_only })) |obs| {
            if (obs.isMissing(plan.response) or exclude(obs, plan.numeric, plan.classes)) continue;
            if (plan.trials) |i| if (obs.isMissing(i)) continue;
            for (plan.interactions) |term| if (exclude(obs, term.numeric, term.classes)) continue :rows;
            return obs;
        }
        return null;
    }

    fn tuple(self: *Reader, classes: []const Effect, obs: Observation) !?[]const Value {
        for (classes, 0..) |c, i| {
            const rank = try c.rank(obs) orelse return null;
            self.key[i] = .{ .num = @floatFromInt(rank) };
        }
        return self.key[0..classes.len];
    }

    fn discover(self: *Reader, classes: []const Effect) !Index {
        const n = classes.len;
        const a = self.budget.allocator();
        const keys = try a.alloc(SortKey, n);
        defer a.free(keys);
        for (keys, 0..) |*key, i| key.* = .{ .col = i };
        const io = classes[0].store.io;
        var index = try Index.init(self.budget, io, self.schema[0..n], n, 0);
        errdefer index.deinit();
        var rows = Tuples{ .reader = self, .classes = classes };
        var sink = Distinct{ .index = &index };
        self.rewind();
        defer self.rewind();
        _ = try agg.reduce(self.budget, io, index.schema, keys, self.input.rows.scan.source.count(), &rows, &sink);
        try index.spool.finishWrites();
        try index.indexSorted(self.budget);
        return index;
    }

    fn append(self: *Reader, count: *usize, column: usize, value: f64) !void {
        if (!std.math.isFinite(value)) return error.InvalidObservation;
        if (value == 0) return;
        self.entries[count.*] = .{ .column = column, .value = value };
        count.* += 1;
    }

    /// Sorted nonzero entries, valid until the next pull. Storage depends
    /// on the number of terms, independent of their expanded widths.
    pub fn nextSparse(self: *Reader) !?SparseRow {
        const obs = try self.eligible() orelse return null;
        const plan = self.plan;
        var count: usize = 0;
        if (plan.intercept) try self.append(&count, 0, 1);
        var pos: usize = @intFromBool(plan.intercept);
        for (plan.numeric) |i| {
            try self.append(&count, pos, obs.cells[i].num);
            pos += 1;
        }
        for (plan.classes) |c| {
            if (try c.rank(obs)) |rank| try self.append(&count, pos + rank, 1);
            pos += c.width();
        }
        for (plan.interactions, self.blocks) |term, *block| {
            var product: f64 = 1;
            for (term.numeric) |i| product *= obs.cells[i].num;
            if (!std.math.isFinite(product)) return error.InvalidObservation;
            if (product == 0) continue;
            const offset = switch (term.classes.len) {
                0 => 0,
                1 => try term.classes[0].rank(obs) orelse continue,
                else => blk: {
                    const key = try self.tuple(term.classes, obs) orelse continue;
                    break :blk try block.cells.?.find(key) orelse return error.MissingLevel;
                },
            };
            try self.append(&count, block.start + offset, product);
        }
        const row = SparseRow{
            .source_number = obs.source_number,
            .entries = self.entries[0..count],
            .y = obs.cells[plan.response].num,
            .trials = if (plan.trials) |i| obs.cells[i].num else 1,
            .frequency = obs.frequency.num,
            .weight = obs.weight.num,
        };
        if (!std.math.isFinite(row.y) or !std.math.isFinite(row.mass()) or !std.math.isFinite(row.trials)) return error.InvalidObservation;
        return row;
    }

    pub fn ensureDense(self: *Reader) !void {
        if (self.x.len == 0) self.x = try self.budget.allocator().alloc(f64, self.width);
    }

    pub fn next(self: *Reader) !?Row {
        try self.ensureDense();
        const row = try self.nextSparse() orelse return null;
        @memset(self.x, 0);
        for (row.entries) |e| self.x[e.column] = e.value;
        return .{
            .source_number = row.source_number,
            .x = self.x,
            .y = row.y,
            .frequency = row.frequency,
            .weight = row.weight,
            .trials = row.trials,
        };
    }
};

const Tuples = struct {
    reader: *Reader,
    classes: []const Effect,

    pub fn rewind(self: *Tuples) void {
        self.reader.rewind();
    }

    pub fn finishIfExhausted(self: *Tuples) !bool {
        return self.reader.input.rows.finishIfExhausted();
    }

    pub fn nextRawInto(self: *Tuples, dst: []u8) !bool {
        while (try self.reader.eligible()) |obs| {
            const key = try self.reader.tuple(self.classes, obs) orelse continue;
            for (key, 0..) |value, i| ct.writeF64(dst[i * 8 ..], value.num);
            return true;
        }
        return false;
    }
};

const Distinct = struct {
    index: *Index,
    pub fn emit(self: *Distinct, key: []const u8, _: []const agg.Accumulator) !void {
        try self.index.appendRawRow(key);
    }
};
