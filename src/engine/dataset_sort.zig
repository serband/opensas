//! Bridge between the interpreter's row-oriented `Dataset` and the out-of-core
//! column tables used by PROC SORT when `OPTIONS MEMSIZE=` opts in.
//!
//! The current interpreter still materializes a Dataset in RAM (streaming I/O
//! and a streaming DATA step are later roadmap PRs). This bridge keeps the
//! sort's working set — packed columns, run buffers, merge heads, and spill
//! blocks — inside the configured memory budget, and returns a normal Dataset
//! row view so all PROC SORT options and write-back behaviour stay unchanged.

const std = @import("std");
const builtin = @import("builtin");
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;
const bp_mod = @import("buffer_pool.zig");
const ct_mod = @import("column_table.zig");
const sort_mod = @import("external_sort.zig");

const BufferPool = bp_mod.BufferPool;
const ColumnTable = ct_mod.ColumnTable;
const ColSpec = ct_mod.ColSpec;

pub const SortKey = struct {
    col: usize,
    desc: bool = false,
};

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

/// Sort `ds.rows` in place through the external merge sorter and refresh the
/// row slices in `ds.arena`. `ds.columns` and its metadata remain untouched.
pub fn sortDataset(allocator: std.mem.Allocator, io_opt: ?std.Io, ds: *Dataset, opts: Options) !sort_mod.SortStats {
    if (ds.rows.items.len <= 1) return .{ .rows_in = ds.rows.items.len, .rows_out = ds.rows.items.len };

    const ncols = ds.columns.items.len;
    const schema = try allocator.alloc(ColSpec, ncols);
    defer allocator.free(schema);

    // Pick fixed strides: numeric is always 8 bytes; character uses the longest
    // stored cell (at least one byte). A declared $32767 column whose actual
    // values are short must not inflate every spill block to 32 KiB.
    var max_cell_width: usize = 8;
    var row_bytes: usize = 0;
    for (ds.columns.items, 0..) |col, ci| {
        switch (col.type) {
            .num => {
                schema[ci] = ColSpec.num(col.name);
                row_bytes = std.math.add(usize, row_bytes, 8) catch return error.MemoryBudgetTooSmall;
            },
            .char => {
                var width: usize = 1;
                for (ds.rows.items) |row| {
                    if (row[ci] == .str) width = @max(width, row[ci].str.len);
                }
                schema[ci] = ColSpec.char(col.name, width);
                max_cell_width = @max(max_cell_width, width);
                row_bytes = std.math.add(usize, row_bytes, width) catch return error.MemoryBudgetTooSmall;
            },
        }
    }

    // The pool's mandatory workspace (scanner + writer blocks per column) can
    // exceed a tight budget with wide schemas; fall back to 4 KiB blocks before
    // declaring the requested budget too small.
    // A merge of at least two runs pins k input scanners plus one output writer,
    // so the pool needs (k+1)*ncols blocks; generation needs 2*ncols+2. Pick a
    // block size that fits both before declaring the budget too small, without
    // shrinking below one cell (a wide character column must still fit a block).
    const min_blocks = @max(@as(usize, 5), @max(ncols * 3, ncols * 2 + 3));
    const min_block = std.mem.alignForward(usize, @max(@as(usize, 4096), max_cell_width), 8);
    var block_size = @max(std.mem.alignForward(usize, @max(opts.block_size, 4096), 8), min_block);
    // Halve rather than snapping directly to 4 KiB: a medium budget shouldn't
    // turn every column into a separate 4 KiB write/pin. Overflow counts as
    // "does not fit" and also shrinks the block.
    while (block_size > min_block) {
        const need = std.math.mul(usize, min_blocks, block_size) catch std.math.maxInt(usize);
        if (need <= opts.memory_limit) break;
        block_size = @max(min_block, std.mem.alignForward(usize, block_size / 2, 8));
    }
    const min_pool_bytes = std.math.mul(usize, min_blocks, block_size) catch return error.MemoryBudgetTooSmall;
    // externalSort needs a run buffer (at least one row + its index) plus the
    // merge head/previous-row buffers. Reserve three row slots so the minimum
    // accepted budget covers both phases; externalSort enforces the exact split.
    const run_reserve = std.math.mul(usize, row_bytes +| 4, 3) catch return error.MemoryBudgetTooSmall;
    const required = std.math.add(usize, min_pool_bytes, run_reserve) catch return error.MemoryBudgetTooSmall;
    if (opts.memory_limit < required) return error.MemoryBudgetTooSmall;

    var pool = try BufferPool.initAuto(allocator, io_opt, opts.memory_limit, block_size);
    defer pool.deinit();
    var input = try ColumnTable.init(allocator, &pool, schema);
    defer input.deinit();
    {
        var writer = try input.writer();
        defer writer.finish();
        for (ds.rows.items) |row| try writer.appendRow(row);
    }

    const engine_keys = try allocator.alloc(sort_mod.SortKey, opts.keys.len);
    defer allocator.free(engine_keys);
    for (opts.keys, 0..) |k, i| engine_keys[i] = .{ .col = k.col, .desc = k.desc };

    const run_budget = @max(@as(usize, 4) * block_size, opts.memory_limit / 2);
    const result = try sort_mod.externalSort(allocator, &pool, &input, .{
        .keys = engine_keys,
        .linguistic = opts.linguistic,
        // NODUPKEY remains in PROC SORT's existing row pass so DUPOUT=,
        // NODUPREC, and all current option interactions stay byte-identical.
        .nodupkey = false,
        .total_memory_budget = opts.memory_limit,
        .run_memory_budget = run_budget,
        .max_merge_fan_in = 16,
    });
    var sorted = result.table;
    defer sorted.deinit();

    var scan = try sorted.scanner(allocator, null);
    defer scan.deinit();
    const values = try allocator.alloc(Value, ncols);
    defer allocator.free(values);

    // Build the replacement row view completely before publishing it. A failed
    // scan/duplication leaves the caller's existing rows intact rather than
    // truncating the dataset. The old row objects remain in ds.arena and are
    // reclaimed with the Dataset (or at step end for an owned in-place target).
    var new_rows: std.ArrayList([]const Value) = .empty;
    errdefer new_rows.deinit(ds.arena);
    try new_rows.ensureTotalCapacity(ds.arena, sorted.row_count);
    while (try scan.nextRow(values)) {
        const row = try ds.arena.alloc(Value, ncols);
        for (values, 0..) |v, ci| {
            row[ci] = switch (v) {
                .num => v,
                .str => |s| .{ .str = try ds.arena.dupe(u8, s) },
            };
        }
        new_rows.appendAssumeCapacity(row);
    }
    var old_rows = ds.rows;
    ds.rows = new_rows;
    new_rows = .empty;
    old_rows.deinit(ds.arena);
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

test "dataset_sort accepts the exact minimum budget with a sub-block remainder" {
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
    // 10 numeric columns => 30 pool blocks plus three (row + index) slots.
    // The 252-byte remainder is real budget and must remain available to the
    // Phase 2 merge-head reserve instead of being rounded away.
    const memory_limit = 30 * 4096 + 3 * (80 + 4);
    const stats = try sortDataset(a, null, &ds, .{
        .keys = &keys,
        .memory_limit = memory_limit,
        .block_size = 4096,
    });
    try std.testing.expectEqual(@as(usize, 2000), stats.rows_out);
    try std.testing.expect(stats.runs_created > 1);
    try std.testing.expect(stats.merge_passes >= 1);
}
