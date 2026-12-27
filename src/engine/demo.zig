//! Runnable proof-of-concept benchmark for the out-of-core OpenSAS engine.
//!
//! Run with:
//!   zig build demo-ooc -Doptimize=ReleaseFast
//!   zig build demo-ooc -Doptimize=ReleaseFast -- --rows 2000000 --budget-mb 12
//!
//! Part A measures the real heap footprint of today's `sas.dataset.Dataset`
//! against the new fixed-stride `ColumnTable` on the same 200,000-row table.
//!
//! Part B runs a full 4-stage SAS-style pipeline (generate -> filter/compute ->
//! external sort -> hash group-by summary) on a dataset ~10x larger than the
//! configured memory budget, measuring actual live heap peak with a
//! `CountingAllocator` and verifying every stage's output.

const std = @import("std");
const sas = @import("sas");
const Value = sas.Value;
const engine = @import("engine");
const BufferPool = engine.BufferPool;
const ColumnTable = engine.ColumnTable;
const ColSpec = engine.ColSpec;

/// Wraps a backing allocator to measure real live and peak heap bytes.
const CountingAllocator = struct {
    parent: std.mem.Allocator,
    current_bytes: usize = 0,
    peak_bytes: usize = 0,

    pub fn init(parent: std.mem.Allocator) CountingAllocator {
        return .{ .parent = parent };
    }

    pub fn resetPeak(self: *CountingAllocator) void {
        self.peak_bytes = self.current_bytes;
    }

    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    fn recordAdd(self: *CountingAllocator, n: usize) void {
        self.current_bytes += n;
        if (self.current_bytes > self.peak_bytes) self.peak_bytes = self.current_bytes;
    }

    fn recordSub(self: *CountingAllocator, n: usize) void {
        self.current_bytes -|= n;
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.parent.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.recordAdd(len);
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.parent.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len >= memory.len) {
            self.recordAdd(new_len - memory.len);
        } else {
            self.recordSub(memory.len - new_len);
        }
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.parent.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len >= memory.len) {
            self.recordAdd(new_len - memory.len);
        } else {
            self.recordSub(memory.len - new_len);
        }
        return ptr;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(memory, alignment, ret_addr);
        self.recordSub(memory.len);
    }
};

fn mb(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

fn elapsedSec(start: std.Io.Clock.Timestamp, io: std.Io) f64 {
    const ns = start.untilNow(io).raw.toNanoseconds();
    return @as(f64, @floatFromInt(ns)) / 1_000_000_000.0;
}

const schema = [_]ColSpec{
    ColSpec.char("usubjid", 16), // e.g. SUBJ-000123
    ColSpec.char("visit", 12), // e.g. WEEK12
    ColSpec.char("arm", 8), // e.g. PLACEBO
    ColSpec.num("age"),
    ColSpec.num("sysbp"),
    ColSpec.num("diabp"),
};

const visits = [_][]const u8{ "SCREEN", "BASELINE", "WEEK04", "WEEK08", "WEEK12", "WEEK24" };
const arms = [_][]const u8{ "PLACEBO", "LOWDOSE", "HIGHDOSE" };

fn formatSubject(buf: *[16]u8, subj_id: usize) []const u8 {
    return std.fmt.bufPrint(buf, "SUBJ-{d:0>6}", .{subj_id}) catch unreachable;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const base_alloc = std.heap.smp_allocator;

    // Parse optional CLI flags.
    var total_rows: usize = 2_000_000;
    var budget_mb: usize = 12;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var ai: usize = 1;
    while (ai < args.len) : (ai += 1) {
        if (std.mem.eql(u8, args[ai], "--rows") and ai + 1 < args.len) {
            ai += 1;
            total_rows = try std.fmt.parseInt(usize, args[ai], 10);
        } else if (std.mem.eql(u8, args[ai], "--budget-mb") and ai + 1 < args.len) {
            ai += 1;
            budget_mb = try std.fmt.parseInt(usize, args[ai], 10);
        }
    }

    var out_buf: [4096]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &out_buf);
    const out = &stdout_w.interface;

    const budget_bytes = budget_mb * 1024 * 1024;
    const block_size = 64 * 1024;
    const raw_row_bytes = engine.column_table.rowByteWidth(&schema);

    try out.print("=================================================================\n", .{});
    try out.print("OpenSAS Out-of-Core Engine Proof of Concept\n", .{});
    try out.print("=================================================================\n\n", .{});

    // ── Part A: Memory footprint comparison (current Dataset vs ColumnTable) ──
    const cmp_rows: usize = 200_000;
    const cmp_raw = @as(u64, cmp_rows) * @as(u64, raw_row_bytes);
    try out.print("Part A: RAM Footprint Comparison ({d} rows, 6 columns, {d} B/row raw = {d:.1} MB)\n", .{
        cmp_rows,
        raw_row_bytes,
        mb(cmp_raw),
    });

    var old_bytes: usize = 0;
    {
        var counter = CountingAllocator.init(base_alloc);
        var arena = std.heap.ArenaAllocator.init(counter.allocator());
        var ds = sas.dataset.Dataset.init(arena.allocator(), "work.vitals");
        for (schema) |c| {
            _ = try ds.addColumn(c.name, if (c.kind == .char) .char else .num);
        }
        var sbuf: [16]u8 = undefined;
        for (0..cmp_rows) |i| {
            const subj = formatSubject(&sbuf, i % 50_000);
            const visit = visits[i % visits.len];
            const arm = arms[i % arms.len];
            try ds.appendRow(&.{
                .{ .str = subj },
                .{ .str = visit },
                .{ .str = arm },
                .{ .num = @floatFromInt(20 + (i % 60)) },
                .{ .num = @floatFromInt(95 + (i % 70)) },
                .{ .num = @floatFromInt(60 + (i % 40)) },
            });
        }
        old_bytes = counter.peak_bytes;
        arena.deinit();
    }

    var new_unspilled_bytes: usize = 0;
    {
        var counter = CountingAllocator.init(base_alloc);
        var pool = try BufferPool.init(counter.allocator(), null, null, cmp_raw + 2 * 1024 * 1024, block_size);
        var tbl = try ColumnTable.init(counter.allocator(), &pool, &schema);
        var w = try tbl.writer();
        var sbuf: [16]u8 = undefined;
        for (0..cmp_rows) |i| {
            const subj = formatSubject(&sbuf, i % 50_000);
            const visit = visits[i % visits.len];
            const arm = arms[i % arms.len];
            try w.appendRow(&.{
                .{ .str = subj },
                .{ .str = visit },
                .{ .str = arm },
                .{ .num = @floatFromInt(20 + (i % 60)) },
                .{ .num = @floatFromInt(95 + (i % 70)) },
                .{ .num = @floatFromInt(60 + (i % 40)) },
            });
        }
        w.finish();
        new_unspilled_bytes = counter.peak_bytes;
        tbl.deinit();
        pool.deinit();
    }

    const old_bpr = @as(f64, @floatFromInt(old_bytes)) / @as(f64, @floatFromInt(cmp_rows));
    const new_bpr = @as(f64, @floatFromInt(new_unspilled_bytes)) / @as(f64, @floatFromInt(cmp_rows));
    try out.print("  Current Dataset (arena AoS) : {d:.1} MB  ({d:.1} B/row)\n", .{ mb(old_bytes), old_bpr });
    try out.print("  New ColumnTable (in RAM)    : {d:.1} MB  ({d:.1} B/row)  -> {d:.2}x smaller\n\n", .{
        mb(new_unspilled_bytes),
        new_bpr,
        old_bpr / new_bpr,
    });
    try out.flush();

    // ── Part B: Direct Cell-for-Cell Parity vs. Current OpenSAS ──────────────
    try out.print("Part B: Direct Cell-for-Cell Parity vs. Current OpenSAS (10000 rows, 256 KB spill cap)\n", .{});
    try out.flush();
    const parity_report = try engine.parity.runParitySuite(
        base_alloc,
        io,
        ".zig-cache/opensas-ooc-parity",
        10_000,
        256 * 1024,
        4096,
    );
    for (parity_report.checks) |c| {
        try out.print("  {s:<40} | {d:>5} rows/grps | {d} {s:<5} | {d} diffs | {s}\n", .{
            c.name,
            c.rows_compared,
            c.runs_or_parts,
            c.note,
            c.diffs,
            if (c.diffs == 0) "PASS" else "FAIL",
        });
    }
    try out.print("\n", .{});
    try out.flush();
    const parity_ok = parity_report.allPassed();

    // ── Part C: Out-of-Core Pipeline (dataset ~10x larger than RAM budget) ────
    const est_old_mb = mb(@as(u64, @intFromFloat(old_bpr * @as(f64, @floatFromInt(total_rows)))));
    const total_raw_bytes = @as(u64, total_rows) * @as(u64, raw_row_bytes);

    try out.print("Part C: Full Out-of-Core Pipeline\n", .{});
    try out.print("  Input rows                  : {d}\n", .{total_rows});
    try out.print("  Raw dataset size            : {d:.1} MB  ({d:.1} MB if loaded in current Dataset)\n", .{ mb(total_raw_bytes), est_old_mb });
    try out.print("  Memory budget               : {d:.1} MB  ({d:.1}x smaller than raw, {d:.1}x smaller than current RAM)\n\n", .{
        mb(budget_bytes),
        mb(total_raw_bytes) / mb(budget_bytes),
        est_old_mb / mb(budget_bytes),
    });
    try out.flush();

    var counter = CountingAllocator.init(base_alloc);
    const ca = counter.allocator();

    var pool = try BufferPool.init(ca, io, ".zig-cache/opensas-ooc-demo", budget_bytes, block_size);
    defer pool.deinit();

    var prng = std.Random.DefaultPrng.init(0xC11C_2026);
    const rng = prng.random();
    const n_subjects: usize = 50_000;

    // Stage 1: Streaming Generate (simulates DATA step OUTPUT)
    const t1 = std.Io.Clock.Timestamp.now(io, .awake);
    var raw_tbl = try ColumnTable.init(ca, &pool, &schema);
    defer raw_tbl.deinit();
    {
        var w = try raw_tbl.writer();
        var sbuf: [16]u8 = undefined;
        for (0..total_rows) |i| {
            const sid = rng.uintLessThan(usize, n_subjects);
            const subj = formatSubject(&sbuf, sid);
            const visit = visits[rng.uintLessThan(usize, visits.len)];
            const arm = arms[sid % arms.len];
            const age: f64 = @floatFromInt(18 + rng.uintLessThan(usize, 65));
            const sysbp: Value = if (i % 97 == 0)
                Value.specialMissing('A')
            else if (i % 131 == 0)
                Value.missing
            else
                .{ .num = @floatFromInt(90 + rng.uintLessThan(usize, 80)) };
            const diabp: Value = .{ .num = @floatFromInt(55 + rng.uintLessThan(usize, 45)) };
            try w.appendRow(&.{
                .{ .str = subj },
                .{ .str = visit },
                .{ .str = arm },
                .{ .num = age },
                sysbp,
                diabp,
            });
        }
        w.finish();
    }
    const d1 = elapsedSec(t1, io);
    try out.print("  [1/4] Generate (DATA OUTPUT)    : {d:>6.2}s | {d} rows ({d:.1} MB raw) | peak heap {d:.1} MB\n", .{
        d1,
        raw_tbl.row_count,
        mb(raw_tbl.rawByteSize()),
        mb(counter.peak_bytes),
    });
    try out.flush();

    // Stage 2: Streaming Filter + Derived Column (simulates DATA step SET + WHERE)
    const t2 = std.Io.Clock.Timestamp.now(io, .awake);
    const derived_schema = [_]ColSpec{
        ColSpec.char("usubjid", 16),
        ColSpec.char("visit", 12),
        ColSpec.num("sysbp"),
        ColSpec.num("map"),
    };
    var filt_tbl = try ColumnTable.init(ca, &pool, &derived_schema);
    defer filt_tbl.deinit();

    var truth_count: usize = 0;
    var truth_map_sum: f64 = 0;
    {
        // Project only the 4 columns we need (col 2 `arm` and col 3 `age` are never read from disk!).
        var scan = try raw_tbl.scanner(ca, &.{ 0, 1, 4, 5 });
        defer scan.deinit();
        var w = try filt_tbl.writer();
        var in_row: [4]Value = undefined;
        while (try scan.nextRow(&in_row)) {
            if (in_row[2].isMissing()) continue;
            const sbp = in_row[2].num;
            if (sbp < 100) continue;
            const dbp = in_row[3].num;
            const map_val = dbp + (sbp - dbp) / 3.0;
            try w.appendRow(&.{ in_row[0], in_row[1], in_row[2], .{ .num = map_val } });
            truth_count += 1;
            truth_map_sum += map_val;
        }
        w.finish();
    }
    raw_tbl.discardBlocks(); // drop raw input once Stage 2 finishes
    const d2 = elapsedSec(t2, io);
    try out.print("  [2/4] Filter+Compute (SET/WHERE): {d:>6.2}s | {d} rows kept ({d:.1} MB raw) | peak heap {d:.1} MB\n", .{
        d2,
        filt_tbl.row_count,
        mb(filt_tbl.rawByteSize()),
        mb(counter.peak_bytes),
    });
    try out.flush();

    // Stage 3: Out-of-Core External Merge Sort (PROC SORT BY usubjid DESCENDING visit)
    const t3 = std.Io.Clock.Timestamp.now(io, .awake);
    const sort_res = try engine.external_sort.externalSort(ca, &pool, &filt_tbl, .{
        .keys = &.{
            .{ .col = 0, .desc = false },
            .{ .col = 1, .desc = true },
        },
        .linguistic = false,
        .nodupkey = false,
        .total_memory_budget = budget_bytes,
        .run_memory_budget = budget_bytes / 2,
        .max_merge_fan_in = 16,
    });
    var sorted_tbl = sort_res.table;
    defer sorted_tbl.deinit();
    filt_tbl.discardBlocks();

    // Verify sort order end-to-end by streaming.
    var sort_ok = (sorted_tbl.row_count == truth_count);
    {
        var scan = try sorted_tbl.scanner(ca, &.{ 0, 1 });
        defer scan.deinit();
        var prev_u: [16]u8 = undefined;
        var prev_v: [12]u8 = undefined;
        var prev_u_len: usize = 0;
        var prev_v_len: usize = 0;
        var has_prev = false;
        var row: [2]Value = undefined;
        while (try scan.nextRow(&row)) {
            if (has_prev) {
                const uc = engine.column_table.cmpCharBytes(prev_u[0..prev_u_len], row[0].str, false);
                if (uc == .gt) {
                    sort_ok = false;
                    break;
                }
                if (uc == .eq) {
                    const vc = engine.column_table.cmpCharBytes(prev_v[0..prev_v_len], row[1].str, false);
                    if (vc == .lt) { // descending visit
                        sort_ok = false;
                        break;
                    }
                }
            }
            @memcpy(prev_u[0..row[0].str.len], row[0].str);
            prev_u_len = row[0].str.len;
            @memcpy(prev_v[0..row[1].str.len], row[1].str);
            prev_v_len = row[1].str.len;
            has_prev = true;
        }
    }
    const d3 = elapsedSec(t3, io);
    try out.print("  [3/4] External Sort (PROC SORT) : {d:>6.2}s | {d} runs, {d} merge pass(es) | order={s} | peak heap {d:.1} MB\n", .{
        d3,
        sort_res.stats.runs_created,
        sort_res.stats.merge_passes,
        if (sort_ok) "PASS" else "FAIL",
        mb(counter.peak_bytes),
    });
    try out.flush();

    // Stage 4: Out-of-Core Radix-Partitioned Hash Aggregation (PROC MEANS / SQL GROUP BY)
    const t4 = std.Io.Clock.Timestamp.now(io, .awake);
    const group_budget_bytes = @max(@as(usize, 64 * 1024), budget_bytes / 8);
    const agg_res = try engine.hash_agg.hashAggregate(ca, &pool, &sorted_tbl, .{
        .group_cols = &.{0},
        .measure_cols = &.{3},
        .num_partitions = 16,
        .group_memory_budget = group_budget_bytes,
    });
    var agg_tbl = agg_res.table;
    defer agg_tbl.deinit();
    sorted_tbl.discardBlocks();

    // Verify exact total count & sum across all groups.
    var check_count: u64 = 0;
    var check_sum: f64 = 0;
    {
        var scan = try agg_tbl.scanner(ca, &.{ 1, 2 });
        defer scan.deinit();
        var row: [2]Value = undefined;
        while (try scan.nextRow(&row)) {
            check_count += @intFromFloat(row[0].num);
            check_sum += row[1].num;
        }
    }
    const sum_rel_err = @abs(check_sum - truth_map_sum) / @max(@as(f64, 1.0), @abs(truth_map_sum));
    const agg_ok = (check_count == truth_count) and (sum_rel_err < 1e-9);
    const d4 = elapsedSec(t4, io);
    try out.print("  [4/4] Hash Agg (MEANS/GROUP BY) : {d:>6.2}s | {d} groups, {d} parts, {d} reparts | exact={s} | peak heap {d:.1} MB\n\n", .{
        d4,
        agg_res.stats.groups_out,
        agg_res.stats.partitions_used,
        agg_res.stats.repartitions,
        if (agg_ok) "PASS" else "FAIL",
        mb(counter.peak_bytes),
    });

    const stats = pool.getStats();
    try out.print("Summary Telemetry:\n", .{});
    try out.print("  Total wall time             : {d:.2}s\n", .{d1 + d2 + d3 + d4});
    try out.print("  Buffer-pool budget          : {d:.1} MB\n", .{mb(budget_bytes)});
    try out.print("  Group hash budget           : {d:.1} MB (per partition)\n", .{mb(group_budget_bytes)});
    try out.print("  Combined budgeted memory    : {d:.1} MB\n", .{mb(budget_bytes + group_budget_bytes)});
    try out.print("  Peak BufferPool RAM         : {d:.1} MB\n", .{mb(stats.peak_resident_bytes)});
    try out.print("  Peak group hash memory      : {d:.1} MB (budget {d:.1} MB)\n", .{ mb(agg_res.stats.peak_group_bytes), mb(group_budget_bytes) });
    try out.print("  Peak TOTAL live heap RAM    : {d:.1} MB (measured by CountingAllocator)\n", .{mb(counter.peak_bytes)});
    try out.print("  Spilled to disk             : {d:.1} MB ({d} block writes)\n", .{ mb(stats.bytes_written_disk), stats.spills_to_disk });
    try out.print("  Reloaded from disk          : {d:.1} MB ({d} block reads)\n", .{ mb(stats.bytes_read_disk), stats.reloads_from_disk });
    try out.print("  Peak spill file size        : {d:.1} MB\n", .{mb(stats.spill_file_high_water_bytes)});
    try out.print("  Verification                : {s}\n", .{if (parity_ok and sort_ok and agg_ok) "ALL PASS" else "FAILED"});
    try out.flush();

    if (!parity_ok or !sort_ok or !agg_ok) std.process.exit(1);
}
