//! Procedure-independent grouping. The scan supplies key and measure vectors.
//! Small group sets need a single pass and no work file. On hash pressure
//! release the entire map before replaying the same scan into a stable sort.
//! Nothing reaches the sink until the algorithm choice is final.
const std = @import("std");
const ct = @import("column_table.zig");
const batch = @import("batch.zig");
const order = @import("order.zig");
const Budget = @import("budget.zig").Budget;
const Value = @import("../value.zig").Value;

pub const Stat = enum { frequency, n, nmiss, sum, min, max, mean };

pub const Accumulator = struct {
    frequency: usize = 0,
    n: usize = 0,
    sum: f64 = 0,
    min: f64 = std.math.inf(f64),
    max: f64 = -std.math.inf(f64),

    pub const fields = 1;

    pub fn updatePacked(self: *Accumulator, bytes: []const u8) !void {
        if (bytes.len == 0) {
            self.frequency += 1;
            return;
        }
        self.update(ct.readF64(bytes));
    }

    pub fn update(self: *Accumulator, x: f64) void {
        self.frequency += 1;
        if (std.math.isNan(x)) {
            // Keep the extreme missing codes until the first observation
            // with a real value. Only PROC SQL exposes those codes.
            if (self.n == 0) {
                if (self.frequency == 1 or Value.missingRank(x) < Value.missingRank(self.min)) self.min = x;
                if (self.frequency == 1 or Value.missingRank(x) > Value.missingRank(self.max)) self.max = x;
            }
            return;
        }
        self.n += 1;
        self.sum += x;
        if (self.n == 1 or x < self.min) self.min = x;
        if (self.n == 1 or x > self.max) self.max = x;
    }

    pub fn sqlValue(self: Accumulator, stat: Stat) f64 {
        if (self.n == 0 and self.frequency != 0) {
            if (stat == .min) return self.min;
            if (stat == .max) return self.max;
        }
        const x = self.get(stat);
        return if (std.math.isInf(x)) Value.missing.num else x;
    }

    pub fn get(self: Accumulator, stat: Stat) f64 {
        return switch (stat) {
            .frequency => @floatFromInt(self.frequency),
            .n => @floatFromInt(self.n),
            .nmiss => @floatFromInt(self.frequency - self.n),
            else => if (self.n == 0) Value.missing.num else switch (stat) {
                .sum => self.sum,
                .min => self.min,
                .max => self.max,
                .mean => self.sum / @as(f64, @floatFromInt(self.n)),
                else => unreachable,
            },
        };
    }
};

pub const Metrics = struct {
    strategy: enum { hash, sorted } = .hash,
    rows: usize = 0,
    selected: usize = 0,
    batches: usize = 0,
    replayed: usize = 0,
    groups: usize = 0,
    hash_peak: usize = 0,
    runs: usize = 0,
    passes: usize = 0,
    spill_write: u64 = 0,
    spill_read: u64 = 0,
};

const sort = @import("external_sort.zig");
const Allocator = std.mem.Allocator;

// Packed input starts with the group columns, followed by one f64 per
// distinct measure. COUNT(*) alone needs no measure in the input row.
const Layout = struct {
    schema: []const ct.ColSpec,
    keys: []const sort.SortKey,
    offsets: []const usize,
    width: usize,

    fn compare(self: Layout, l: []const u8, r: []const u8) std.math.Order {
        return sort.compareRawRows(self.schema, self.offsets, self.keys, false, l, r);
    }

    fn normalize(self: Layout, key: []u8) void {
        for (self.offsets, 0..) |off, i| {
            if (self.schema[i].kind != .num) continue;
            const k = ct.readF64(key[off..]);
            if (k == 0) ct.writeF64(key[off..], 0);
            if (std.math.isNan(k)) ct.writeF64(key[off..], Value.specialMissing(Value.missingChar(k)).num);
        }
    }

    fn newState(self: Layout, comptime State: type, a: Allocator) ![]State {
        const n = (self.schema.len - self.keys.len) / State.fields;
        const state = try a.alloc(State, @max(1, n));
        @memset(state, .{});
        return state;
    }

    fn update(self: Layout, comptime State: type, state: []State, row: []const u8) !void {
        const size = State.fields * 8;
        if (row.len == self.width) return state[0].updatePacked(&.{});
        for (state, 0..) |*acc, i| try acc.updatePacked(row[self.width + i * size ..][0..size]);
    }
};

fn Entry(comptime State: type) type {
    return struct {
        key: []const u8,
        state: []const State,

        fn less(layout: Layout, l: @This(), r: @This()) bool {
            return layout.compare(l.key, r.key) == .lt;
        }
    };
}

fn collect(comptime State: type, layout: Layout, map: *std.StringHashMapUnmanaged([]State), table_allocator: Allocator, a: Allocator, input: anytype, stats: *Metrics) ![]Entry(State) {
    const raw = try a.alloc(u8, try ct.rowByteWidth(layout.schema));
    while (try input.nextRawInto(raw)) {
        stats.selected += 1;
        const key = raw[0..layout.width];
        layout.normalize(key);
        const g = try map.getOrPut(table_allocator, key);
        if (!g.found_existing) {
            g.key_ptr.* = try a.dupe(u8, key);
            g.value_ptr.* = try layout.newState(State, a);
        }
        try layout.update(State, g.value_ptr.*, raw);
    }
    const entries = try a.alloc(Entry(State), map.count());
    var iter = map.iterator();
    for (entries) |*entry| {
        const g = iter.next().?;
        entry.* = .{ .key = g.key_ptr.*, .state = g.value_ptr.* };
    }
    std.mem.sortUnstable(Entry(State), entries, layout, Entry(State).less);
    return entries;
}

fn hashGroups(comptime State: type, layout: Layout, budget: *Budget, input: anytype, sink: anytype, stats: *Metrics) !bool {
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    var map: std.StringHashMapUnmanaged([]State) = .empty;
    defer map.deinit(budget.allocator());
    const entries = collect(State, layout, &map, budget.allocator(), arena.allocator(), input, stats) catch |err| {
        if (err == error.OutOfMemory and budget.exceeded) return false;
        return err;
    };
    for (entries) |e| try sink.emit(e.key, e.state);
    stats.groups = entries.len;
    return true;
}

// One group survives across sorted rows. Stable sorting preserves
// floating-point addition order across batches and merge passes.
fn Fold(comptime State: type, comptime Sink: type) type {
    return struct {
        sink: Sink,
        layout: Layout,
        key: []u8,
        state: []State,
        started: bool = false,
        groups: usize = 0,

        fn flush(self: *@This()) !void {
            if (!self.started) return;
            try self.sink.emit(self.key, self.state);
            self.groups += 1;
            self.started = false;
            @memset(self.state, .{});
        }

        pub fn appendRawRow(self: *@This(), raw: []const u8) !void {
            const k = raw[0..self.key.len];
            if (self.started and self.layout.compare(self.key, k) != .eq) try self.flush();
            if (!self.started) @memcpy(self.key, k);
            self.started = true;
            try self.layout.update(State, self.state, raw);
        }
    };
}

/// Reduce a rewindable scan or join pipeline. Only hash-table pressure
/// can request replay. Input, sink and spill errors propagate unchanged.
pub fn reduce(budget: *Budget, io: std.Io, schema: []const ct.ColSpec, keys: []const sort.SortKey, count: ?usize, input: anytype, sink: anytype) !Metrics {
    return reduceWith(Accumulator, budget, io, schema, keys, count, input, sink);
}

/// State owns no external storage. Each group starts with default-initialized
/// cells, each consuming State.fields successive numeric columns per row.
/// Both algorithms visit the observations within each group in source order.
pub fn reduceWith(comptime State: type, budget: *Budget, io: std.Io, schema: []const ct.ColSpec, keys: []const sort.SortKey, count: ?usize, input: anytype, sink: anytype) !Metrics {
    if (keys.len == 0 or keys.len > schema.len) return error.SchemaMismatch;
    if ((schema.len - keys.len) % State.fields != 0 or
        (schema.len == keys.len and State != Accumulator)) return error.SchemaMismatch;
    for (schema[keys.len..]) |spec| if (spec.kind != .num) return error.SchemaMismatch;
    const a = budget.allocator();
    const offsets = try a.alloc(usize, keys.len);
    defer a.free(offsets);
    var width: usize = 0;
    for (keys, 0..) |key, i| {
        if (key.col != i) return error.SchemaMismatch;
        offsets[i] = width;
        width += schema[i].width;
    }
    const layout = Layout{ .schema = schema, .keys = keys, .offsets = offsets, .width = width };
    var stats = Metrics{};
    var child = Budget{ .parent = a, .limit = (budget.limit - budget.used) / 2 };
    if (!try hashGroups(State, layout, &child, input, sink, &stats)) {
        std.debug.assert(child.used == 0);
        stats.strategy = .sorted;
        stats.replayed = stats.selected;
        input.rewind();
        const key = try a.alloc(u8, width);
        defer a.free(key);
        const state = try layout.newState(State, a);
        defer a.free(state);
        var fold = Fold(State, @TypeOf(sink)){ .sink = sink, .layout = layout, .key = key, .state = state };
        const sorted = try order.executeRows(budget, io, schema, count, input, &fold, .{ .keys = keys });
        try fold.flush();
        stats.selected = sorted.stats.rows_in;
        stats.groups = fold.groups;
        stats.runs = sorted.stats.runs_created;
        stats.passes = sorted.stats.merge_passes;
        stats.spill_write = sorted.pool.bytes_written_disk;
        stats.spill_read = sorted.pool.bytes_read_disk;
    }
    stats.hash_peak = child.peak;
    return stats;
}

pub const Plan = struct {
    projection: [2]usize,
    schema: [2]ct.ColSpec,
    range: @import("../io.zig").ObservationRange = .{},
    filter: batch.Filter,
    max_batch: usize = 1024,
    columns: usize = 2,

    /// Bind names once, outside the batch loop. The caller specifies whether
    /// missing keys form groups and how the results should be presented.
    pub fn bind(ds: *const @import("../dataset.zig").Dataset, key: []const u8, measure: ?[]const u8, include_missing: bool) ?Plan {
        const k = ds.indexOf(key) orelse return null;
        const c = ds.columns.items[k];
        const spec = if (c.type == .num) ct.ColSpec.num(c.name) else ct.ColSpec.char(c.name, c.len orelse return null);
        const filter: batch.Filter = if (include_missing) .all else .{ .present = 0 };
        // COUNT(*) reads and spills only the group key.
        const name = measure orelse return .{
            .projection = .{ k, undefined },
            .schema = .{ spec, undefined },
            .filter = filter,
            .columns = 1,
        };
        const m = ds.indexOf(name) orelse return null;
        if (ds.columns.items[m].type != .num) return null;
        return .{ .projection = .{ k, m }, .schema = .{ spec, ct.ColSpec.num(ds.columns.items[m].name) }, .filter = filter };
    }

    pub fn execute(self: *const Plan, budget: *Budget, io: std.Io, source: batch.Source, sink: anytype) !Metrics {
        var scan = try batch.Scan.open(budget, source, .{ .columns = self.projection[0..self.columns], .schema = self.schema[0..self.columns] }, self.filter, self.max_batch);
        defer scan.batch.deinit();
        scan.range = self.range;

        const Single = struct {
            target: @TypeOf(sink),
            pub fn emit(wrapper: *@This(), key: []const u8, state: []const Accumulator) !void {
                try wrapper.target.emit(key, state[0]);
            }
        };
        var adapter = Single{ .target = sink };
        var rows = batch.Rows{ .scan = &scan };
        var stats = try reduce(budget, io, self.schema[0..self.columns], &.{.{ .col = 0 }}, source.count(), &rows, &adapter);
        if (stats.selected != scan.selected) return error.IncompleteRead;
        stats.rows = scan.rows;
        stats.batches = scan.batches;
        if (source.count()) |n| if (stats.rows != @min(n, self.range.last)) return error.IncompleteRead;
        return stats;
    }
};
