//! Bridge between the interpreter's row-oriented `Dataset` and the out-of-core
//! column tables used by PROC SORT when `OPTIONS MEMSIZE=` opts in.
//!
//! The input already lives in the session. Scan only BY keys and row IDs,
//! then publish the reordered row references after the last successful merge.
//! The original rows and their character cells keep their Dataset lifetime.

const std = @import("std");
const builtin = @import("builtin");
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;
const batch = @import("batch.zig");
const order = @import("order.zig");
const Budget = @import("budget.zig").Budget;
const ct_mod = @import("column_table.zig");
const sort_mod = @import("external_sort.zig");

const ColSpec = ct_mod.ColSpec;
pub const SortKey = sort_mod.SortKey;

/// Installed once by the CLI, silent in the library and WASM by default.
pub var trace_plan = false;

pub const Options = struct {
    keys: []const SortKey,
    linguistic: bool = false,
    memory_limit: usize,
    block_size: usize = 64 * 1024,
};

/// Allocator for engine-owned buffers. These buffers must really be released
/// when evicted, so the arena used for interpreter metadata is wrong here.
pub fn engineAllocator() std.mem.Allocator {
    return if (builtin.target.cpu.arch.isWasm())
        std.heap.wasm_allocator
    else
        std.heap.smp_allocator;
}

const Reorder = struct {
    ds: *Dataset,
    rows: std.ArrayList([]const Value) = .empty,

    pub fn appendRawRow(self: *Reorder, row: []const u8) !void {
        const id = std.mem.readInt(u64, row[row.len - 8 ..][0..8], .little);
        if (id >= self.ds.rowCount() or self.rows.items.len >= self.ds.rowCount()) return error.SchemaMismatch;
        self.rows.appendAssumeCapacity(self.ds.row(@intCast(id)));
    }
};

pub fn sortDataset(allocator: std.mem.Allocator, io_opt: ?std.Io, ds: *Dataset, opts: Options) !sort_mod.SortStats {
    if (ds.rowCount() <= 1) return .{ .rows_in = ds.rowCount(), .rows_out = ds.rowCount() };
    var budget = Budget{ .parent = allocator, .limit = opts.memory_limit };
    defer std.debug.assert(budget.used == 0);
    return execute(&budget, io_opt, ds, opts) catch |err| {
        if (err == error.OutOfMemory and budget.exceeded) return error.MemoryBudgetTooSmall;
        return err;
    };
}

fn execute(budget: *Budget, io: ?std.Io, ds: *Dataset, opts: Options) !sort_mod.SortStats {
    const a = budget.allocator();
    const n = opts.keys.len;
    const schema = try a.alloc(ColSpec, n + 1);
    defer a.free(schema);
    const columns = try a.alloc(usize, n + 1);
    defer a.free(columns);
    const keys = try a.alloc(SortKey, n);
    defer a.free(keys);
    for (opts.keys, 0..) |key, i| {
        if (key.col >= ds.columns.items.len) return error.SchemaMismatch;
        const col = ds.columns.items[key.col];
        columns[i] = key.col;
        keys[i] = .{ .col = i, .desc = key.desc };
        if (col.type == .num) {
            schema[i] = ColSpec.num(col.name);
        } else {
            // A declared $32767 key may only hold a few bytes.
            var width: usize = 1;
            for (ds.rows.items) |row| {
                if (row[key.col] != .str) return error.SchemaMismatch;
                width = @max(width, row[key.col].str.len);
            }
            schema[i] = ColSpec.char(col.name, width);
        }
    }
    columns[n] = batch.Projection.row_id;
    schema[n] = ColSpec.num("");
    var scan = try batch.Scan.open(budget, .{ .memory = ds }, .{ .columns = columns, .schema = schema }, .all, 1024);
    defer scan.batch.deinit();

    // The replacement view belongs to the session just like the original.
    // PROC SORT applies NODUPREC, NODUPKEY and DUPOUT to the complete rows.
    var dest = Reorder{ .ds = ds };
    errdefer dest.rows.deinit(ds.arena);
    try dest.rows.ensureTotalCapacity(ds.arena, ds.rowCount());
    const result = try order.execute(budget, io, &scan, &dest, .{
        .keys = keys,
        .linguistic = opts.linguistic,
        .block_size = opts.block_size,
    });
    if (dest.rows.items.len != ds.rowCount()) return error.IncompleteRead;
    try @import("cancel.zig").check(.publish);
    ds.rows.deinit(ds.arena);
    ds.rows = dest.rows;
    if (trace_plan) std.debug.print("OPENSAS_PLAN scan=memory columns={d} op=sort sink=memory rows={d} batches={d} output={d} limit={d} peak={d} runs={d} passes={d} spill_write={d} spill_read={d}\n", .{
        n, scan.rows, scan.batches, ds.rowCount(), budget.limit, budget.peak, result.stats.runs_created, result.stats.merge_passes, result.pool.bytes_written_disk, result.pool.bytes_read_disk,
    });
    return result.stats;
}

test "dataset_sort spills within the configured budget and matches sortRows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ds = Dataset.init(a, "work.d");
    _ = try ds.addColumn("grp", .char);
    _ = try ds.addColumn("val", .num);
    _ = try ds.addColumn("seq", .num);
    var prng = std.Random.DefaultPrng.init(0xD00D);
    const rng = prng.random();
    const groups = [_][]const u8{ "BETA", "alpha", "ALPHA", "a", "a  ", "gamma" };
    const specials = [_]Value{ Value.missing, Value.specialMissing('A'), Value.specialMissing('_'), .{ .num = -2 }, .{ .num = 0 }, .{ .num = 7 } };
    for (0..6000) |i| {
        const g = groups[rng.uintLessThan(usize, groups.len)];
        const v = specials[rng.uintLessThan(usize, specials.len)];
        try ds.appendRow(&.{ .{ .str = g }, v, .{ .num = @floatFromInt(i) } });
    }

    const keys = [_]SortKey{ .{ .col = 0 }, .{ .col = 1, .desc = true } };
    var ref_rows = try a.alloc([]const Value, ds.rows.items.len);
    for (ds.rows.items, 0..) |row, i| ref_rows[i] = row;
    const RefCtx = struct {
        fn less(_: @This(), l: []const Value, r: []const Value) bool {
            const c = ct_mod.cmpCharBytes(l[0].str, r[0].str, false);
            if (c != .eq) return c == .lt;
            const n = ct_mod.cmpNumF64(l[1].num, r[1].num);
            if (n != .eq) return n == .gt;
            return false;
        }
    };
    std.sort.block([]const Value, ref_rows, RefCtx{}, RefCtx.less);

    const stats = try sortDataset(a, null, &ds, .{ .keys = &keys, .memory_limit = 256 * 1024, .block_size = 4096 });
    try std.testing.expect(stats.runs_created > 1);
    try std.testing.expectEqual(ref_rows.len, ds.rows.items.len);
    for (ref_rows, ds.rows.items) |want, got| {
        try std.testing.expect(ct_mod.cmpCharBytes(want[0].str, got[0].str, false) == .eq);
        if (want[1].isMissing()) try std.testing.expectEqual(Value.missingChar(want[1].num), Value.missingChar(got[1].num)) else try std.testing.expectEqual(want[1].num, got[1].num);
        try std.testing.expectEqual(want[2].num, got[2].num);
    }
}

test "dataset_sort fits wide character cells with smaller blocks under a tight budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ds = Dataset.init(a, "work.wide");
    _ = try ds.addColumn("wide", .char);
    _ = try ds.addColumn("n", .num);
    var buf: [5000]u8 = undefined;
    @memset(&buf, 'x');
    for (0..40) |i| try ds.appendRow(&.{ .{ .str = buf[0..] }, .{ .num = @floatFromInt(i % 7) } });

    const keys = [_]SortKey{.{ .col = 1, .desc = true }};
    const stats = try sortDataset(a, null, &ds, .{
        .keys = &keys,
        .memory_limit = 256 * 1024,
        .block_size = 64 * 1024,
    });
    try std.testing.expect(stats.rows_out == 40);
    for (ds.rows.items, 0..) |row, i| {
        try std.testing.expectEqual(@as(usize, 5000), row[0].str.len);
        if (i > 0) try std.testing.expect(ds.rows.items[i - 1][1].num >= row[1].num);
    }
}

test "dataset_sort fits a many-column table in the previous minimum budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ds = Dataset.init(a, "work.min");
    for (0..10) |ci| {
        var name_buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "x{d}", .{ci});
        _ = try ds.addColumn(name, .num);
    }
    var row: [10]Value = undefined;
    for (0..2000) |r| {
        for (0..10) |ci| row[ci] = .{ .num = @floatFromInt((r * (ci + 3) + ci) % 1009) };
        try ds.appendRow(&row);
    }

    const keys = [_]SortKey{.{ .col = 0 }};
    // The original 10-column bridge needed 30 blocks and three row slots.
    // Only the BY key and row ID enter the sorter now.
    const memory_limit = 30 * 4096 + 3 * (80 + 4);
    const stats = try sortDataset(a, null, &ds, .{
        .keys = &keys,
        .memory_limit = memory_limit,
        .block_size = 4096,
    });
    try std.testing.expectEqual(@as(usize, 2000), stats.rows_out);
    try std.testing.expectEqual(1, stats.runs_created);
    try std.testing.expectEqual(0, stats.merge_passes);
    for (ds.rows.items[1..], 0..) |row_out, i| try std.testing.expect(ds.row(i)[0].num <= row_out[0].num);
}
