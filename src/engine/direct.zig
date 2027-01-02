//! Point reads address an immutable physical source. Key reads instead
//! share the ordered, spillable lookup index used by SQL equality joins.
const std = @import("std");
const batch = @import("batch.zig");
const join = @import("join.zig");
const ct = @import("column_table.zig");
const work = @import("work.zig");
const Budget = @import("budget.zig").Budget;
const Dataset = @import("../dataset.zig").Dataset;
const Pdv = @import("../pdv.zig").Pdv;
const Value = @import("../value.zig").Value;

/// Operator-owned storage. Borrowed characters expire at the next probe.
pub const Access = struct {
    sources: []const batch.Source,
    budget: *Budget,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    raw: []u8 = &.{},
    cells: []Value = &.{},
    seen: ?join.Matches = null,
    single_pass: bool,
    probes: usize = 0,
    hits: usize = 0,
    index_bytes: u64 = 0,

    pub fn deinit(self: *Access) void {
        if (self.seen) |*bits| bits.deinit();
        self.arena.deinit();
    }

    pub fn repeated(self: *Access, total: usize, obs: usize) !bool {
        if (self.seen == null) self.seen = try join.Matches.init(self.budget, self.io, total);
        if (try self.seen.?.contains(obs)) return true;
        try self.seen.?.mark(obs);
        return false;
    }

    pub fn read(self: *Access, member: usize, row: usize, columns: usize) ![]const Value {
        try @import("cancel.zig").check(.index_probe);
        self.hits += 1;
        const src = self.sources[member];
        const a = self.arena.allocator();
        if (self.cells.len < columns) self.cells = try a.alloc(Value, columns);
        const cells = self.cells[0..columns];
        switch (src) {
            .memory => |ds| return ds.row(row),
            .work => |ds| {
                const f = ds.work_file.?;
                if (self.raw.len < f.width) self.raw = try a.alloc(u8, f.width);
                const raw = self.raw[0..f.width];
                try f.read(row, raw);
                work.unpack(ds, raw, cells);
            },
            .native => |reader| {
                try reader.seekRow(row);
                if (!try reader.nextRow(cells)) return error.IncompleteRead;
            },
            else => return error.SchemaMismatch,
        }
        return cells;
    }
};

/// The first columns in an ordered projection form its key. Preserve
/// the original PDV slot mapping when the projection changes order.
pub const KeyCursor = struct {
    ds: *const Dataset,
    columns: []usize,
    slots: []usize,
    probe: []Value,
    previous: []Value,
    saved: std.heap.ArenaAllocator,
    fresh: bool = true,
    ordered: ?join.Index = null,
    cells: []Value,
    positions: []usize = &.{},
    cursor: usize = 0,

    pub fn init(a: std.mem.Allocator, ds: *const Dataset, names: []const []const u8, slots: []const usize) !KeyCursor {
        if (names.len == 0 or names.len > slots.len) return error.SchemaMismatch;
        const columns = try a.alloc(usize, slots.len);
        for (names, 0..) |name, i| {
            const col = ds.indexOf(name) orelse return error.SchemaMismatch;
            if (std.mem.indexOfScalar(usize, columns[0..i], col) != null) return error.SchemaMismatch;
            columns[i] = col;
        }
        var n = names.len;
        for (0..slots.len) |i| {
            if (std.mem.indexOfScalar(usize, columns[0..names.len], i) != null) continue;
            columns[n] = i;
            n += 1;
        }
        const mapped = try a.alloc(usize, n);
        for (mapped, columns) |*slot, i| slot.* = slots[i];
        return .{
            .ds = ds,
            .columns = columns,
            .slots = mapped,
            .probe = try a.alloc(Value, names.len),
            .previous = try a.alloc(Value, names.len),
            .saved = std.heap.ArenaAllocator.init(a),
            .cells = try a.alloc(Value, n),
        };
    }

    pub fn deinit(self: *KeyCursor) void {
        if (self.ordered) |*index| index.deinit();
        self.saved.deinit();
    }

    fn compare(a: Value, b: Value) std.math.Order {
        return switch (a) {
            .num => ct.cmpNumF64(a.num, b.num),
            .str => ct.cmpCharBytes(a.str, b.str, false),
        };
    }

    fn less(self: *const KeyCursor, i: usize, j: usize) bool {
        const x = self.ds.row(i);
        const y = self.ds.row(j);
        for (self.columns[0..self.probe.len]) |col| {
            const cmp = compare(x[col], y[col]);
            if (cmp != .eq) return cmp == .lt;
        }
        return i < j;
    }

    fn compareProbe(self: *const KeyCursor, i: usize) std.math.Order {
        const row = self.ds.row(self.positions[i]);
        for (self.probe, 0..) |v, k| {
            const cmp = compare(row[self.columns[k]], v);
            if (cmp != .eq) return cmp;
        }
        return .eq;
    }

    /// Ordinary execution already owns boxed rows. Sort only their
    /// positions, including on WASM where the disk engine is unavailable.
    fn resident(self: *KeyCursor, a: std.mem.Allocator, restart: bool) !bool {
        if (self.positions.len == 0) {
            self.positions = try a.alloc(usize, self.ds.rowCount());
            for (self.positions, 0..) |*pos, i| pos.* = i;
            std.mem.sort(usize, self.positions, self, less);
        }
        if (restart) {
            var lo: usize = 0;
            var hi = self.positions.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (self.compareProbe(mid) == .lt) lo = mid + 1 else hi = mid;
            }
            self.cursor = lo;
        }
        if (self.cursor == self.positions.len or self.compareProbe(self.cursor) != .eq) return false;
        const row = self.ds.row(self.positions[self.cursor]);
        for (self.columns, self.cells) |col, *cell| cell.* = row[col];
        self.cursor += 1;
        return true;
    }

    pub fn lookup(self: *KeyCursor, a: std.mem.Allocator, access: ?*Access, pdv: *const Pdv, reset: bool) !bool {
        var restart = reset or self.fresh;
        for (self.probe, 0..) |*v, k| {
            v.* = pdv.vars.items[self.slots[k]].value;
            if ((v.* == .num) != (self.ds.columns.items[self.columns[k]].type == .num)) return error.TypeMismatch;
            if (!restart and compare(v.*, self.previous[k]) != .eq) restart = true;
        }
        if (restart) {
            _ = self.saved.reset(.retain_capacity);
            for (self.probe, self.previous) |v, *p|
                p.* = if (v == .str) .{ .str = try self.saved.allocator().dupe(u8, v.str) } else v;
            self.fresh = false;
        }
        const ctx = access orelse return self.resident(a, restart);
        if (self.ordered == null) {
            const src = ctx.sources[0];
            const schema = try batch.fileSchema(ctx.arena.allocator(), src, self.columns);
            self.ordered = try join.Index.build(ctx.budget, ctx.io, src, .{ .schema = schema, .columns = self.columns }, self.probe.len);
            ctx.index_bytes = self.ordered.?.stats.index_write;
        }
        const index = &self.ordered.?;
        if (restart) try index.seek(self.probe);
        const found = try index.next(self.probe, self.cells);
        if (found) ctx.hits += 1;
        return found;
    }
};
