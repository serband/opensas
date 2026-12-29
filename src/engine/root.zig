//! Out-of-core execution engine prototype for OpenSAS.
//!
//! Self-contained, zero-dependency Zig implementation of the four DuckDB-style
//! primitives needed to run SAS workloads larger than RAM:
//!   1. `buffer_pool`  — memory-budgeted block pool with LRU disk spill
//!   2. `column_table` — fixed-stride columnar storage (`f64` + padded char)
//!   3. `external_sort`— stable K-way external merge sort (SAS 9.4 ordering)
//!   4. `hash_agg`     — radix-partitioned spilling hash aggregation
//!
//! All existing OpenSAS execution paths remain untouched in this PoC.

const std = @import("std");
const Value = @import("../value.zig").Value;
const proc = @import("../proc.zig");

pub const buffer_pool = @import("buffer_pool.zig");
pub const column_table = @import("column_table.zig");
pub const external_sort = @import("external_sort.zig");
pub const hash_agg = @import("hash_agg.zig");
pub const dataset_sort = @import("dataset_sort.zig");
pub const spill = @import("spill.zig");
pub const parity = @import("parity.zig");

pub const BufferPool = buffer_pool.BufferPool;
pub const ColumnTable = column_table.ColumnTable;
pub const ColSpec = column_table.ColSpec;
pub const DataChunk = column_table.DataChunk;

test "buffer_pool enforces strict memory limit and preserves spilled blocks" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const block_size = 4096;
    const mem_limit = block_size * 4; // only 4 blocks allowed in RAM

    var pool = try BufferPool.init(alloc, io, ".zig-cache/test-ooc-bp", mem_limit, block_size);
    defer pool.deinit();

    var ids: [32]buffer_pool.BlockId = undefined;
    for (0..ids.len) |i| {
        const id = try pool.allocBlock();
        const buf = pool.blocks.items[id].data.?;
        @memset(buf, @intCast(i));
        pool.unpin(id, true);
        ids[i] = id;
    }

    try std.testing.expect(pool.stats.peak_resident_bytes <= mem_limit);
    try std.testing.expect(pool.stats.evictions > 0);
    try std.testing.expect(pool.stats.spills_to_disk > 0);

    // Reload every block and confirm byte-for-byte integrity.
    for (0..ids.len) |i| {
        const buf = try pool.pin(ids[i]);
        try std.testing.expectEqual(@as(u8, @intCast(i)), buf[0]);
        try std.testing.expectEqual(@as(u8, @intCast(i)), buf[block_size - 1]);
        pool.unpin(ids[i], false);
    }
    try std.testing.expect(pool.stats.reloads_from_disk > 0);
    try std.testing.expect(pool.stats.peak_resident_bytes <= mem_limit);

    // Discard all blocks and ensure active count drops to 0.
    for (ids) |id| pool.discard(id);
    try std.testing.expectEqual(@as(usize, 0), pool.stats.active_blocks);
}

test "buffer_pool removes only its own spill file and preserves the directory" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const test_dir = ".zig-cache/test-ooc-safe-spill";
    const keep_name = "keep.txt";
    const legacy_spill_name = "spill.bin";
    const cwd = std.Io.Dir.cwd();

    cwd.deleteTree(io, test_dir) catch {};
    defer cwd.deleteTree(io, test_dir) catch {};
    {
        var dir = try cwd.createDirPathOpen(io, test_dir, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = keep_name, .data = "do not delete" });
        try dir.writeFile(io, .{ .sub_path = legacy_spill_name, .data = "also keep this" });
    }

    var spill_path: []u8 = undefined;
    {
        var pool = try BufferPool.init(alloc, io, test_dir, 32 * 1024, 4096);
        defer pool.deinit();
        const spill_name = pool.spill_file_name orelse return error.TestUnexpectedResult;
        try std.testing.expect(!std.mem.eql(u8, spill_name, keep_name));
        try std.testing.expect(!std.mem.eql(u8, spill_name, "spill.bin"));
        spill_path = try std.fs.path.join(alloc, &.{ test_dir, spill_name });

        // The file is unlinked immediately while its handle stays usable, so
        // even a crashed process cannot leave the spill data on disk.
        try std.testing.expect(pool.spill_unlinked);
        if (@import("builtin").os.tag != .windows) {
            try std.testing.expectError(error.FileNotFound, cwd.openFile(io, spill_path, .{}));
            const st = try pool.spill_file.?.stat(io);
            try std.testing.expectEqual(@as(@TypeOf(st.permissions.toMode()), 0o600), st.permissions.toMode() & 0o777);
        }

        // Force at least one eviction so the unique spill file is actually used.
        for (0..9) |i| {
            const id = try pool.allocBlock();
            @memset(pool.blocks.items[id].data.?, @intCast(i));
            pool.unpin(id, true);
        }
        try std.testing.expect(pool.stats.spills_to_disk > 0);
    }
    defer alloc.free(spill_path);

    // The pool's own file is gone; unrelated contents of the directory survive.
    try std.testing.expectError(error.FileNotFound, cwd.openFile(io, spill_path, .{}));
    var dir = try cwd.openDir(io, test_dir, .{});
    defer dir.close(io);
    for ([_][]const u8{ keep_name, legacy_spill_name }) |name| {
        const kept = try dir.openFile(io, name, .{});
        kept.close(io);
    }
}

test "buffer_pool works without filesystem (WASM fallback mode)" {
    const alloc = std.testing.allocator;
    const block_size = 4096;
    var pool = try BufferPool.init(alloc, null, null, block_size * 4, block_size);
    defer pool.deinit();

    var ids: [12]buffer_pool.BlockId = undefined;
    for (0..ids.len) |i| {
        const id = try pool.allocBlock();
        @memset(pool.blocks.items[id].data.?, @intCast(i + 10));
        pool.unpin(id, true);
        ids[i] = id;
    }
    for (0..ids.len) |i| {
        const buf = try pool.pin(ids[i]);
        try std.testing.expectEqual(@as(u8, @intCast(i + 10)), buf[0]);
        pool.unpin(ids[i], false);
    }
    try std.testing.expectEqual(@as(u64, 0), pool.stats.spills_to_disk);
    try std.testing.expect(pool.stats.peak_resident_bytes <= block_size * 4);
}

test "column_table preserves all 28 SAS special missings and projection" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var pool = try BufferPool.init(alloc, io, ".zig-cache/test-ooc-ct", 32 * 1024, 4096);
    defer pool.deinit();

    const schema = [_]ColSpec{
        ColSpec.char("code", 8),
        ColSpec.num("val"),
        ColSpec.char("unused", 16),
    };
    var tbl = try ColumnTable.init(alloc, &pool, &schema);
    defer tbl.deinit();

    var w = try tbl.writer();
    const special_letters = "_.ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    for (special_letters) |ch| {
        const mv: Value = if (ch == '.') Value.missing else Value.specialMissing(ch);
        var cbuf: [1]u8 = .{ch};
        try w.appendRow(&.{ .{ .str = &cbuf }, mv, .{ .str = "padding_test" } });
    }
    try w.appendRow(&.{ .{ .str = "REAL" }, .{ .num = 42.5 }, .{ .str = "x" } });
    w.finish();

    // Projected scan reads only cols 0 and 1 (col 2 is never pinned).
    var scan = try tbl.scanner(alloc, &.{ 0, 1 });
    defer scan.deinit();
    var out: [2]Value = undefined;
    for (special_letters) |ch| {
        try std.testing.expect(try scan.nextRow(&out));
        try std.testing.expectEqual(ch, out[0].str[0]);
        try std.testing.expect(out[1].isMissing());
        try std.testing.expectEqual(ch, Value.missingChar(out[1].num));
    }
    try std.testing.expect(try scan.nextRow(&out));
    try std.testing.expectEqualStrings("REAL", out[0].str);
    try std.testing.expectEqual(@as(f64, 42.5), out[1].num);
    try std.testing.expect(!try scan.nextRow(&out));
}

test "external_sort matches sas.proc.sortRows across multi-pass spilling" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const block_size = 4096;
    const total_budget = 64 * 1024; // tiny 64 KB budget to force many runs + passes

    var pool = try BufferPool.init(alloc, io, ".zig-cache/test-ooc-sort", total_budget, block_size);
    defer pool.deinit();

    const schema = [_]ColSpec{
        ColSpec.char("grp", 6),
        ColSpec.num("x"),
        ColSpec.num("seq"),
    };
    var input = try ColumnTable.init(alloc, &pool, &schema);
    defer input.deinit();

    var ref_arena = std.heap.ArenaAllocator.init(alloc);
    defer ref_arena.deinit();
    const ra = ref_arena.allocator();
    var ref_rows: std.ArrayList([]const Value) = .empty;

    var prng = std.Random.DefaultPrng.init(0x5EED_1234);
    const rng = prng.random();
    const grps = [_][]const u8{ "BETA", "alpha", "ALPHA", "beta", "GAMMA", "a", "a  " };
    const specials = [_]Value{
        Value.specialMissing('_'),
        Value.missing,
        Value.specialMissing('A'),
        Value.specialMissing('Z'),
    };

    var w = try input.writer();
    const n_rows = 2500;
    for (0..n_rows) |i| {
        const g = grps[rng.uintLessThan(usize, grps.len)];
        const v: Value = if (rng.uintLessThan(u8, 10) < 2)
            specials[rng.uintLessThan(usize, specials.len)]
        else
            .{ .num = @floatFromInt(rng.intRangeAtMost(i32, -5, 5)) };
        const seq = Value{ .num = @floatFromInt(i) };
        try w.appendRow(&.{ .{ .str = g }, v, seq });

        const rc = try ra.alloc(Value, 3);
        rc[0] = .{ .str = g };
        rc[1] = v;
        rc[2] = seq;
        try ref_rows.append(ra, rc);
    }
    w.finish();

    // Sort with ASCII + descending numeric + stability check.
    proc.sortRows(ref_rows.items, &.{
        .{ .idx = 0, .desc = false },
        .{ .idx = 1, .desc = true },
    });

    const res = try external_sort.externalSort(alloc, &pool, &input, .{
        .keys = &.{
            .{ .col = 0, .desc = false },
            .{ .col = 1, .desc = true },
        },
        .linguistic = false,
        .nodupkey = false,
        .total_memory_budget = total_budget,
        .run_memory_budget = 24 * 1024,
        .max_merge_fan_in = 4,
    });
    var sorted = res.table;
    defer sorted.deinit();

    try std.testing.expect(res.stats.runs_created > 1);
    try std.testing.expect(res.stats.merge_passes >= 1);
    try std.testing.expectEqual(n_rows, sorted.row_count);
    try std.testing.expect(pool.stats.peak_resident_bytes <= total_budget);

    var scan = try sorted.scanner(alloc, null);
    defer scan.deinit();
    var out: [3]Value = undefined;
    for (ref_rows.items) |expected| {
        try std.testing.expect(try scan.nextRow(&out));
        try std.testing.expectEqualStrings(std.mem.trimEnd(u8, expected[0].str, " "), out[0].str);
        if (expected[1].isMissing()) {
            try std.testing.expect(out[1].isMissing());
            try std.testing.expectEqual(Value.missingChar(expected[1].num), Value.missingChar(out[1].num));
        } else {
            try std.testing.expectEqual(expected[1].num, out[1].num);
        }
        // Stability: exact original row sequence must match OpenSAS's stable sort!
        try std.testing.expectEqual(expected[2].num, out[2].num);
    }
    try std.testing.expect(!try scan.nextRow(&out));

    // Also verify NODUPKEY removes duplicate keys accurately.
    const dedup_res = try external_sort.externalSort(alloc, &pool, &input, .{
        .keys = &.{.{ .col = 0, .desc = false }},
        .linguistic = false,
        .nodupkey = true,
        .total_memory_budget = total_budget,
        .run_memory_budget = 24 * 1024,
        .max_merge_fan_in = 4,
    });
    var deduped = dedup_res.table;
    defer deduped.deinit();
    // "a" and "a  " are equal under SAS blank-padding rules -> 6 distinct groups.
    try std.testing.expectEqual(@as(usize, 6), deduped.row_count);
}

test "hash_agg computes exact SAS group stats across spilled partitions" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var pool = try BufferPool.init(alloc, io, ".zig-cache/test-ooc-agg", 64 * 1024, 4096);
    defer pool.deinit();

    const schema = [_]ColSpec{
        ColSpec.char("key", 8),
        ColSpec.num("val"),
    };
    var input = try ColumnTable.init(alloc, &pool, &schema);
    defer input.deinit();

    var w = try input.writer();
    const vals = [_]struct { k: []const u8, v: Value }{
        .{ .k = "A", .v = .{ .num = 10 } },
        .{ .k = "A  ", .v = .{ .num = 20 } }, // blank-padded match with "A"
        .{ .k = "A", .v = Value.missing }, // ignored in N/SUM/MEAN/MIN/MAX
        .{ .k = "B", .v = Value.specialMissing('X') }, // all missing group -> N=0
        .{ .k = "C", .v = .{ .num = -5 } },
        .{ .k = "C", .v = .{ .num = 15 } },
    };
    for (vals) |row| {
        try w.appendRow(&.{ .{ .str = row.k }, row.v });
    }
    w.finish();

    const res = try hash_agg.hashAggregate(alloc, &pool, &input, .{
        .group_cols = &.{0},
        .measure_cols = &.{1},
        .num_partitions = 4,
    });
    var out = res.table;
    defer out.deinit();

    try std.testing.expectEqual(@as(usize, 3), out.row_count);
    var scan = try out.scanner(alloc, null);
    defer scan.deinit();
    var row: [6]Value = undefined;
    var found_a = false;
    var found_b = false;
    var found_c = false;
    while (try scan.nextRow(&row)) {
        if (std.mem.eql(u8, row[0].str, "A")) {
            found_a = true;
            try std.testing.expectEqual(@as(f64, 2), row[1].num);
            try std.testing.expectEqual(@as(f64, 30), row[2].num);
            try std.testing.expectEqual(@as(f64, 15), row[3].num);
            try std.testing.expectEqual(@as(f64, 10), row[4].num);
            try std.testing.expectEqual(@as(f64, 20), row[5].num);
        } else if (std.mem.eql(u8, row[0].str, "B")) {
            found_b = true;
            try std.testing.expectEqual(@as(f64, 0), row[1].num);
            try std.testing.expect(row[2].isMissing());
            try std.testing.expect(row[3].isMissing());
            try std.testing.expect(row[4].isMissing());
            try std.testing.expect(row[5].isMissing());
        } else if (std.mem.eql(u8, row[0].str, "C")) {
            found_c = true;
            try std.testing.expectEqual(@as(f64, 2), row[1].num);
            try std.testing.expectEqual(@as(f64, 10), row[2].num);
            try std.testing.expectEqual(@as(f64, 5), row[3].num);
            try std.testing.expectEqual(@as(f64, -5), row[4].num);
            try std.testing.expectEqual(@as(f64, 15), row[5].num);
        }
    }
    try std.testing.expect(found_a and found_b and found_c);
}

test "hash_agg recursively re-partitions when a bucket exceeds its group budget" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const block_size = 4096;
    const pool_budget = 512 * 1024;
    var pool = try BufferPool.init(alloc, io, ".zig-cache/test-ooc-agg-repartition", pool_budget, block_size);
    defer pool.deinit();

    const schema = [_]ColSpec{
        ColSpec.char("key", 8),
        ColSpec.num("val"),
    };
    var input = try ColumnTable.init(alloc, &pool, &schema);
    defer input.deinit();

    const n_rows: usize = 4000;
    var w = try input.writer();
    var key_buf: [16]u8 = undefined;
    for (0..n_rows) |i| {
        const key = try std.fmt.bufPrint(&key_buf, "K{d:0>5}", .{i});
        try w.appendRow(&.{ .{ .str = key }, .{ .num = @floatFromInt(i) } });
    }
    w.finish();

    // 16 KiB is far too small to hold ~1000 distinct groups at once, so the
    // initial buckets must split recursively while still producing every group.
    const res = try hash_agg.hashAggregate(alloc, &pool, &input, .{
        .group_cols = &.{0},
        .measure_cols = &.{1},
        .num_partitions = 4,
        .group_memory_budget = 16 * 1024,
    });
    var out = res.table;
    defer out.deinit();

    try std.testing.expectEqual(n_rows, res.stats.groups_out);
    try std.testing.expect(res.stats.repartitions > 0);
    try std.testing.expect(res.stats.max_repartition_depth > 0);
    try std.testing.expect(res.stats.peak_groups_in_memory < n_rows);
    try std.testing.expect(res.stats.peak_group_bytes > 0);
    try std.testing.expect(res.stats.peak_group_bytes <= 16 * 1024);
    try std.testing.expectEqual(n_rows, out.row_count);

    var scan = try out.scanner(alloc, &.{ 1, 2 });
    defer scan.deinit();
    var row: [2]Value = undefined;
    var count_total: usize = 0;
    var sum_total: f64 = 0;
    while (try scan.nextRow(&row)) {
        try std.testing.expectEqual(@as(f64, 1), row[0].num);
        count_total += @intFromFloat(row[0].num);
        sum_total += row[1].num;
    }
    try std.testing.expectEqual(n_rows, count_total);
    const expected_sum = @as(f64, @floatFromInt(n_rows * (n_rows - 1) / 2));
    try std.testing.expect(@abs(sum_total - expected_sum) < 1e-6);
}

test "hash_agg fails loudly when the group budget cannot hold even one group" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var pool = try BufferPool.init(alloc, io, ".zig-cache/test-ooc-agg-tiny-budget", 64 * 1024, 4096);
    defer pool.deinit();

    const schema = [_]ColSpec{
        ColSpec.char("key", 8),
        ColSpec.num("val"),
    };
    var input = try ColumnTable.init(alloc, &pool, &schema);
    defer input.deinit();
    var w = try input.writer();
    try w.appendRow(&.{ .{ .str = "A" }, .{ .num = 1 } });
    try w.appendRow(&.{ .{ .str = "A" }, .{ .num = 2 } });
    w.finish();

    try std.testing.expectError(error.AggMemoryBudgetExceeded, hash_agg.hashAggregate(alloc, &pool, &input, .{
        .group_cols = &.{0},
        .measure_cols = &.{1},
        .num_partitions = 4,
        .group_memory_budget = 1,
    }));
}

test "end-to-end cell-for-cell parity vs OpenSAS PROC SORT, PROC SQL, PROC MEANS" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const report = try parity.runParitySuite(
        alloc,
        io,
        ".zig-cache/test-ooc-parity",
        2500,
        96 * 1024,
        4096,
    );
    for (report.checks) |c| {
        try std.testing.expectEqual(@as(usize, 0), c.diffs);
        try std.testing.expect(c.rows_compared > 0);
    }
}
