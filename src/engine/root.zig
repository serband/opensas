//! Out-of-core execution engine for OpenSAS.
//!
//! Self-contained, zero-dependency Zig primitives for running SAS workloads
//! larger than RAM:
//!   1. `buffer_pool`  — memory-budgeted block pool with LRU disk spill
//!   2. `column_table` — fixed-stride columnar storage (`f64` + padded char)
//!   3. `external_sort`— stable K-way external merge sort (SAS 9.4 ordering)
//!   4. `dataset_sort` — bridge from interpreter Datasets to externalSort
//!
//! DATA, SORT, SQL and grouped plans share scans, budgets and ordered row adapters.

const std = @import("std");
const Value = @import("../value.zig").Value;
const proc = @import("../proc.zig");

pub const buffer_pool = @import("buffer_pool.zig");
pub const column_table = @import("column_table.zig");
pub const external_sort = @import("external_sort.zig");
pub const dataset_sort = @import("dataset_sort.zig");
pub const spill = @import("spill.zig");
pub const cancel = @import("cancel.zig");
pub const Budget = @import("budget.zig").Budget;
pub const member_files = @import("member_files.zig");
pub const delivery = @import("delivery.zig");
pub const resources = @import("resources.zig");
pub const batch = @import("batch.zig");
pub const order = @import("order.zig");
pub const work = @import("work.zig");
pub const output = @import("output.zig");
pub const direct = @import("direct.zig");
pub const join = @import("join.zig");
pub const aggregate = @import("aggregate.zig");
pub const stream_sort = @import("stream_sort.zig");

pub const BufferPool = buffer_pool.BufferPool;
pub const ColumnTable = column_table.ColumnTable;
pub const ColSpec = column_table.ColSpec;
pub const DataChunk = column_table.DataChunk;

test "buffer_pool enforces strict memory limit and preserves spilled blocks" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const block_size = 4096;
    const mem_limit = block_size * 4; // only 4 blocks allowed in RAM
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const spill_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(spill_dir);

    var pool = try BufferPool.init(alloc, io, spill_dir, mem_limit, block_size);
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
    const keep_name = "keep.txt";
    const legacy_spill_name = "spill.bin";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(test_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = keep_name, .data = "do not delete" });
    try tmp.dir.writeFile(io, .{ .sub_path = legacy_spill_name, .data = "also keep this" });

    var spill_name: []u8 = undefined;
    {
        var pool = try BufferPool.init(alloc, io, test_dir, 32 * 1024, 4096);
        defer pool.deinit();
        spill_name = try alloc.dupe(u8, pool.spill_file_name orelse return error.TestUnexpectedResult);
        try std.testing.expect(!std.mem.eql(u8, spill_name, keep_name));
        try std.testing.expect(!std.mem.eql(u8, spill_name, "spill.bin"));

        // The file is unlinked immediately while its handle stays usable, so
        // even a crashed process cannot leave the spill data on disk.
        try std.testing.expect(pool.spill_unlinked);
        if (@import("builtin").os.tag != .windows) {
            try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, spill_name, .{}));
            const st = try pool.spill_file.?.raw.stat(io);
            try std.testing.expectEqual(@as(@TypeOf(st.permissions.toMode()), 0o600), st.permissions.toMode() & 0o777);
        }

        // Force at least one eviction so the unique spill file is actually used.
        for (0..9) |i| {
            const id = try pool.allocBlock();
            @memset(pool.blocks.items[id].data.?, @intCast(i));
            pool.unpin(id, true);
        }
        try std.testing.expect(pool.stats.spills_to_disk > 0);
        // Pool.deinit runs at the end of this block; the directory check below
        // sees the post-deinit state.
    }
    defer alloc.free(spill_name);

    // The pool's own file is gone; unrelated contents of the directory survive.
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, spill_name, .{}));
    for ([_][]const u8{ keep_name, legacy_spill_name }) |name| {
        const kept = try tmp.dir.openFile(io, name, .{});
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

test "buffer_pool initAuto fails closed on an unusable explicit work dir" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const saved_work_dir = spill.explicitWorkDir();
    defer spill.setWorkDir(saved_work_dir);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);
    const missing = try std.fs.path.join(alloc, &.{ base, "missing" });
    defer alloc.free(missing);

    spill.setWorkDir(missing);
    try std.testing.expectError(error.SpillIoError, BufferPool.initAuto(alloc, io, 64 * 1024, 4096));
}

test "column_table preserves all 28 SAS special missings and projection" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const spill_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(spill_dir);
    var pool = try BufferPool.init(alloc, io, spill_dir, 32 * 1024, 4096);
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
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const spill_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(spill_dir);

    var pool = try BufferPool.init(alloc, io, spill_dir, total_budget, block_size);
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

test "one grouped plan survives vector boundaries, signed zero and forced multi-pass spill" {
    const t = std.testing;
    const Dataset = @import("../dataset.zig").Dataset;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ds = Dataset.init(arena.allocator(), "input");
    _ = try ds.addColumn("measure", .num);
    _ = try ds.addColumn("unused", .char);
    _ = try ds.addColumn("key", .num);
    // Each key is spread across widely separated batches. A skipped batch
    // of missing keys must not act like EOF. Include a skewed zero group.
    for ("_.ABCDEFGHIJKLMNOPQRSTUVWXYZ") |letter| {
        try ds.appendRow(&.{ Value.missing, .{ .str = "x" }, Value.specialMissing(letter) });
    }
    for (0..24) |pass| {
        for (0..1301) |i| {
            const key: f64 = if (i == 0 and pass == 0) -0.0 else @floatFromInt(i);
            const x: Value = if (i == 1 or pass == 0) Value.specialMissing('A') else .{ .num = @floatFromInt(pass) };
            try ds.appendRow(&.{ x, .{ .str = "x" }, .{ .num = key } });
        }
    }
    for (0..100) |_| try ds.appendRow(&.{ Value.missing, .{ .str = "x" }, .{ .num = 0 } });
    const Check = struct {
        count: usize = 0,
        pub fn emit(self: *@This(), key: []const u8, acc: aggregate.Accumulator) !void {
            try std.testing.expectEqual(@as(f64, @floatFromInt(self.count)), column_table.readF64(key));
            try std.testing.expectEqual(@as(usize, if (self.count == 0) 124 else 24), acc.frequency);
            if (self.count == 1) {
                try std.testing.expectEqual(0, acc.n);
                for ([_]aggregate.Stat{ .sum, .min, .max, .mean }) |s| try std.testing.expect(std.math.isNan(acc.get(s)));
            } else {
                try std.testing.expectEqual(23, acc.n);
                try std.testing.expectEqual(276.0, acc.get(.sum));
                try std.testing.expectEqual(12.0, acc.get(.mean));
                try std.testing.expectEqual(1.0, acc.get(.min));
                try std.testing.expectEqual(23.0, acc.get(.max));
            }
            self.count += 1;
        }
    };
    var plan = aggregate.Plan.bind(&ds, "key", "measure", false).?;
    for ([_]usize{ 1, 7, 1024 }, [_]usize{ 2048, 2048, 128 }) |capacity, kib| {
        var budget = Budget{ .parent = t.allocator, .limit = kib * 1024 };
        var check = Check{};
        plan.max_batch = capacity;
        const metrics = try plan.execute(&budget, t.io, .{ .memory = &ds }, &check);
        try t.expectEqual(1301, check.count);
        try t.expectEqual(31324, metrics.selected);
        try t.expectEqual(0, budget.used);
        try t.expect(budget.peak <= budget.limit);
        if (kib == 128) {
            try t.expect(metrics.strategy == .sorted and metrics.passes >= 2 and metrics.spill_write > 0);
        } else {
            try t.expect(metrics.strategy == .hash and metrics.spill_write == 0);
        }
    }
}

test "WORK keeps a full first buffer in RAM and spills on the next observation" {
    const t = std.testing;
    const Dataset = @import("../dataset.zig").Dataset;
    for ([_]usize{ 0, 8, 9, 17 }) |n| {
        var budget = Budget{ .parent = t.allocator, .limit = 1024 };
        defer std.debug.assert(budget.used == 0);
        var spool = work.Spool{};
        try spool.init(&budget, t.io, 16);
        defer spool.deinit();
        const ds = try Dataset.createOwned(t.allocator, "work.sample");
        defer ds.deinit();
        _ = try ds.addColumn("key", .num);
        _ = try ds.addColumn("text", .char);
        ds.setLen("text", 8);
        for (0..n) |i| {
            const row = try spool.reserve();
            column_table.writeF64(row, if (i == 0) Value.specialMissing('Z').num else @floatFromInt(i));
            column_table.writeCharPadded(row[8..], if (i == 0) "first" else "later");
        }
        try spool.install(ds);
        try t.expectEqual(n, ds.rowCount());
        try t.expectEqual(n > 8, ds.work_file != null);
        try t.expectEqual(if (n > 8) n * 16 else 0, spool.written);
        try t.expect(spool.file == null);
        if (ds.work_file) |file| {
            try t.expectEqual(0, ds.rows.items.len);
            var raw: [16]u8 = undefined;
            try file.read(n - 1, &raw);
            try t.expectEqual(@as(f64, @floatFromInt(n - 1)), column_table.readF64(&raw));
            try t.expectError(error.Damaged, file.read(n, &raw));
            if (n == 17) {
                try file.handle.raw.setLength(t.io, n * 16 - 1);
                try t.expectError(error.Damaged, work.materialize(ds));
                try t.expectEqual(0, ds.rows.items.len);
                try t.expect(ds.work_file != null);
                continue;
            }
            try work.materialize(ds);
        }
        try t.expectEqual(n, ds.rows.items.len);
        if (n > 0) {
            try t.expectEqual(@as(u8, 'Z'), Value.missingChar(ds.row(0)[0].num));
            try t.expectEqualStrings("first", ds.row(0)[1].str);
            try t.expectEqualStrings("later", ds.row(n - 1)[1].str);
        }
    }
}

test "outer join match bits survive page eviction and bound memory" {
    const t = std.testing;
    var budget = Budget{ .parent = t.allocator, .limit = 32768 };
    defer t.expectEqual(0, budget.used) catch unreachable;
    var matches = try join.Matches.init(&budget, t.io, 120003);
    defer matches.deinit();
    try t.expect(matches.file != null);
    for ([_]usize{ 0, 32767, 32768, 120002, 15 }) |i| try matches.mark(i);
    for ([_]usize{ 32768, 15, 120002, 32767, 0 }) |i| try t.expect(try matches.contains(i));
    for ([_]usize{ 1, 32766, 32769, 120001, 14 }) |i| try t.expect(!try matches.contains(i));
}

test "engine resource counts overlapping files, short reads, rewrites and spool ownership transfers" {
    const t = std.testing;
    var c = resources.Counters{};
    resources.active = &c;
    defer resources.active = null;
    var budget = Budget{ .parent = t.allocator, .limit = 128 };
    {
        const ds = try @import("../dataset.zig").Dataset.createOwned(t.allocator, "work.a");
        defer ds.deinit();
        _ = try ds.addColumn("x", .num);
        {
            var spool = work.Spool{};
            try spool.init(&budget, t.io, 8);
            defer spool.deinit();
            for (0..3) |i| column_table.writeF64(try spool.reserve(), @floatFromInt(i));
            try spool.install(ds);
        }
        try t.expectEqual(budget.peak, c.operator_peak);
        try t.expect(c.operator_peak >= 16 and c.operator_peak <= budget.limit);
        try t.expectEqual(24, c.work_live);
        try t.expectEqual(0, budget.used);
        {
            var file = try BufferPool.anonymousFile(t.allocator, t.io);
            defer file.close(t.io);
            try file.writePositionalAll(t.io, "1234", 0);
            try file.writePositionalAll(t.io, "xyz", 1);
            var buf: [8]u8 = undefined;
            try t.expectEqual(4, try file.readPositionalAll(t.io, &buf, 0));
            try t.expectEqualStrings("1xyz", buf[0..4]);
            try ds.work_file.?.read(0, &buf);
            try ds.work_file.?.read(0, &buf);
            try t.expectEqual(20, c.temp_read);
            try t.expectEqual(31, c.temp_written);
            try t.expectEqual(28, c.work_live);
        }
        try t.expectEqual(24, c.work_live);
    }
    try t.expectEqual(0, c.work_live);
    try t.expectEqual(28, c.work_peak);
}
