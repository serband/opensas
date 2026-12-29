//! Out-of-core K-way external merge sort matching SAS 9.4 ordering rules.
//!
//! Phase 1 (Run Generation):
//!   Streams fixed-stride rows from the input `ColumnTable` into a bounded
//!   in-memory run buffer, sorts row indices stably with exact SAS comparison
//!   (`._ < . < .A .. .Z < real numbers`, blank-padded chars, optional
//!   `SORTSEQ=LINGUISTIC` case-fold), and writes each sorted run back into a
//!   temporary `ColumnTable` backed by the `BufferPool` (which spills to disk).
//!
//! Phase 2 (K-Way Merge, multi-pass when needed):
//!   Repeatedly merges up to `fan_in` runs using a min-heap (tie-breaking on
//!   `(run_index, row_in_run)` so equal keys stay strictly stable). Each merged
//!   batch immediately discards its input runs' blocks to reclaim RAM and disk
//!   spill slots. Optional `NODUPKEY` removes duplicate keys on the final pass.

const std = @import("std");
const bp_mod = @import("buffer_pool.zig");
const ct_mod = @import("column_table.zig");
const BufferPool = bp_mod.BufferPool;
const ColumnTable = ct_mod.ColumnTable;
const ColSpec = ct_mod.ColSpec;

pub const Error = ct_mod.Error;

pub const SortKey = struct {
    col: usize,
    desc: bool = false,
};

pub const SortOptions = struct {
    keys: []const SortKey,
    linguistic: bool = false,
    nodupkey: bool = false,
    /// Total memory ceiling covering BOTH the run buffer and the buffer pool.
    total_memory_budget: usize,
    /// Max bytes for the Phase 1 in-memory run buffer (clamped safely below total).
    run_memory_budget: usize,
    /// Upper cap on runs merged simultaneously in one pass.
    max_merge_fan_in: usize = 16,
};

pub const SortStats = struct {
    runs_created: usize = 0,
    merge_passes: usize = 0,
    rows_in: usize = 0,
    rows_out: usize = 0,
    duplicates_dropped: usize = 0,
};

fn computeColOffsets(allocator: std.mem.Allocator, schema: []const ColSpec) Error![]usize {
    const offs = try allocator.alloc(usize, schema.len);
    var cur: usize = 0;
    for (schema, 0..) |c, i| {
        offs[i] = cur;
        cur += c.width;
    }
    return offs;
}

fn compareRawRows(
    schema: []const ColSpec,
    offsets: []const usize,
    keys: []const SortKey,
    linguistic: bool,
    a: []const u8,
    b: []const u8,
) std.math.Order {
    for (keys) |k| {
        const col = schema[k.col];
        const off = offsets[k.col];
        const sa = a[off .. off + col.width];
        const sb = b[off .. off + col.width];
        const ord = switch (col.kind) {
            .num => ct_mod.cmpNumF64(ct_mod.readF64(sa), ct_mod.readF64(sb)),
            .char => ct_mod.cmpCharBytes(sa, sb, linguistic),
        };
        if (ord != .eq) return if (k.desc) ord.invert() else ord;
    }
    return .eq;
}

fn keysEqual(
    schema: []const ColSpec,
    offsets: []const usize,
    keys: []const SortKey,
    linguistic: bool,
    a: []const u8,
    b: []const u8,
) bool {
    return compareRawRows(schema, offsets, keys, linguistic, a, b) == .eq;
}

/// Sort `input` into a newly returned `ColumnTable` owned by the caller.
pub fn externalSort(
    allocator: std.mem.Allocator,
    pool: *BufferPool,
    input: *const ColumnTable,
    opts: SortOptions,
) Error!struct { table: ColumnTable, stats: SortStats } {
    var stats = SortStats{ .rows_in = input.row_count };
    const orig_pool_limit = pool.memory_limit;
    defer pool.setMemoryLimit(orig_pool_limit) catch {};

    // Empty input: return empty table with identical schema.
    if (input.row_count == 0) {
        const out = try ColumnTable.init(allocator, pool, input.schema);
        return .{ .table = out, .stats = stats };
    }

    const row_bytes = input.row_bytes;
    const ncols = input.schema.len;
    if (ncols == 0) return error.SchemaMismatch;
    const col_offsets = try computeColOffsets(allocator, input.schema);
    defer allocator.free(col_offsets);

    // Reserve enough pool budget for input scanner + output writer (2 blocks per col).
    const min_pool_bytes = @max(@as(usize, 4) * pool.block_size, (ncols * 2 + 2) * pool.block_size);
    const desired_run = @min(opts.run_memory_budget, if (opts.total_memory_budget > min_pool_bytes) opts.total_memory_budget - min_pool_bytes else 0);
    const bytes_per_entry = row_bytes + @sizeOf(u32);
    const max_rows_per_run = desired_run / @max(@as(usize, 1), bytes_per_entry);
    if (max_rows_per_run == 0) return error.OutOfBufferMemory;
    const run_buf_bytes = @min(desired_run, max_rows_per_run * row_bytes);
    const run_idx_bytes = max_rows_per_run * @sizeOf(u32);

    // Tighten pool limit while the run buffer is allocated so combined RAM stays
    // strictly inside `total_memory_budget`.
    const run_bytes = run_buf_bytes + run_idx_bytes;
    if (opts.total_memory_budget < min_pool_bytes + run_bytes) return error.OutOfBufferMemory;
    try pool.setMemoryLimit(opts.total_memory_budget - run_bytes);

    var runs: std.ArrayList(ColumnTable) = .empty;
    errdefer {
        for (runs.items) |*r| r.deinit();
        runs.deinit(allocator);
    }

    // ── Phase 1: Sorted Run Generation ───────────────────────────────────────
    {
        const run_buf = try allocator.alloc(u8, max_rows_per_run * row_bytes);
        defer allocator.free(run_buf);
        const indices = try allocator.alloc(u32, max_rows_per_run);
        defer allocator.free(indices);

        var scan = try input.scanner(allocator, null);
        defer scan.deinit();

        const SortCtx = struct {
            buf: []const u8,
            row_bytes: usize,
            schema: []const ColSpec,
            offsets: []const usize,
            keys: []const SortKey,
            ling: bool,

            fn less(ctx: @This(), ia: u32, ib: u32) bool {
                const a_off = @as(usize, ia) * ctx.row_bytes;
                const b_off = @as(usize, ib) * ctx.row_bytes;
                return compareRawRows(
                    ctx.schema,
                    ctx.offsets,
                    ctx.keys,
                    ctx.ling,
                    ctx.buf[a_off .. a_off + ctx.row_bytes],
                    ctx.buf[b_off .. b_off + ctx.row_bytes],
                ) == .lt;
            }
        };

        while (true) {
            var n: usize = 0;
            while (n < max_rows_per_run) {
                const dst = run_buf[n * row_bytes .. (n + 1) * row_bytes];
                if (!try scan.nextRawInto(dst)) break;
                indices[n] = @intCast(n);
                n += 1;
            }
            if (n == 0) break;

            // Stable merge sort on indices preserves SAS tie order.
            std.sort.block(u32, indices[0..n], SortCtx{
                .buf = run_buf,
                .row_bytes = row_bytes,
                .schema = input.schema,
                .offsets = col_offsets,
                .keys = opts.keys,
                .ling = opts.linguistic,
            }, SortCtx.less);

            // Release input scanner pins before writing if memory is tight.
            const single_run_final = (scan.cur_row >= input.row_count and runs.items.len == 0);
            if (single_run_final) scan.releasePins();

            var run_tbl = try ColumnTable.init(allocator, pool, input.schema);
            errdefer run_tbl.deinit();
            var w = try run_tbl.writer();
            var prev_row: ?[]const u8 = null;
            for (indices[0..n]) |idx| {
                const r = run_buf[@as(usize, idx) * row_bytes .. (@as(usize, idx) + 1) * row_bytes];
                if (single_run_final and opts.nodupkey) {
                    if (prev_row) |p| {
                        if (keysEqual(input.schema, col_offsets, opts.keys, opts.linguistic, p, r)) {
                            stats.duplicates_dropped += 1;
                            continue;
                        }
                    }
                    prev_row = r;
                }
                try w.appendRawRow(r);
            }
            w.finish();

            try runs.append(allocator, run_tbl);
            stats.runs_created += 1;
        }
    }

    // Run buffer is now freed — restore the full BufferPool memory budget for merging!
    try pool.setMemoryLimit(orig_pool_limit);

    // Fast path: everything fit in a single sorted run.
    if (runs.items.len == 1) {
        const out = runs.pop().?;
        runs.deinit(allocator);
        stats.rows_out = out.row_count;
        return .{ .table = out, .stats = stats };
    }

    // ── Phase 2: Multi-Pass K-Way Merge ──────────────────────────────────────
    // Ensure `fan_in` scanners + 1 output writer fit inside the pool's block
    // budget, and reserve the merge heads/previous-row buffers OUTSIDE the pool
    // from the same total memory budget. Use the caller's total budget, not the
    // already-rounded pool limit, so a sub-block remainder is not discarded.
    // Choose the largest fan-in that fits; if even a two-way merge cannot, fail
    // instead of exceeding MEMSIZE.
    var fan_in: usize = 0;
    var merge_pool_limit: usize = orig_pool_limit;
    const merge_budget = opts.total_memory_budget;
    if (merge_budget / pool.block_size >= 2) {
        const max_by_pool = merge_budget / pool.block_size / ncols;
        const max_candidate = @min(opts.max_merge_fan_in, if (max_by_pool > 1) max_by_pool - 1 else 0);
        var k = max_candidate;
        while (k >= 2) : (k -= 1) {
            const reserve = std.math.mul(usize, row_bytes, k + 1) catch continue;
            if (merge_budget <= reserve) continue;
            const after = merge_budget - reserve;
            const blocks = after / pool.block_size;
            if (blocks >= (k + 1) * ncols) {
                fan_in = k;
                merge_pool_limit = blocks * pool.block_size;
                break;
            }
        }
    }
    if (fan_in < 2) return error.OutOfBufferMemory;
    try pool.setMemoryLimit(merge_pool_limit);

    while (runs.items.len > 1) {
        stats.merge_passes += 1;
        var next_runs: std.ArrayList(ColumnTable) = .empty;
        errdefer {
            for (next_runs.items) |*r| r.deinit();
            next_runs.deinit(allocator);
        }

        const is_final_pass = runs.items.len <= fan_in;
        var start: usize = 0;
        while (start < runs.items.len) {
            const end = @min(start + fan_in, runs.items.len);
            const batch = runs.items[start..end];
            if (batch.len == 1) {
                try next_runs.append(allocator, batch[0]);
                // Zero out moved entry so cleanup doesn't double-free.
                batch[0].col_blocks = &.{};
                batch[0].schema = &.{};
                batch[0].rows_per_block = &.{};
                start = end;
                continue;
            }

            var merged = try mergeBatch(
                allocator,
                pool,
                batch,
                col_offsets,
                opts.keys,
                opts.linguistic,
                is_final_pass and opts.nodupkey,
                &stats.duplicates_dropped,
            );
            errdefer merged.deinit();

            // Immediately free input run blocks to reclaim RAM & disk slots.
            for (batch) |*r| r.deinit();
            try next_runs.append(allocator, merged);
            start = end;
        }

        runs.deinit(allocator);
        runs = next_runs;
    }

    const final_tbl = runs.pop().?;
    runs.deinit(allocator);
    stats.rows_out = final_tbl.row_count;
    return .{ .table = final_tbl, .stats = stats };
}

fn mergeBatch(
    allocator: std.mem.Allocator,
    pool: *BufferPool,
    batch: []ColumnTable,
    col_offsets: []const usize,
    keys: []const SortKey,
    linguistic: bool,
    dedup: bool,
    duplicates_dropped: *usize,
) Error!ColumnTable {
    const k = batch.len;
    const schema = batch[0].schema;
    const row_bytes = batch[0].row_bytes;

    var out = try ColumnTable.init(allocator, pool, schema);
    errdefer out.deinit();

    const scanners = try allocator.alloc(ct_mod.TableScanner, k);
    defer allocator.free(scanners);
    var opened: usize = 0;
    defer {
        for (scanners[0..opened]) |*s| s.deinit();
    }
    for (0..k) |i| {
        scanners[i] = try batch[i].scanner(allocator, null);
        opened += 1;
    }

    // One head-row buffer per run in the merge batch.
    const heads_buf = try allocator.alloc(u8, k * row_bytes);
    defer allocator.free(heads_buf);

    const HeapEntry = struct {
        run_idx: usize,
        seq: u64,
    };

    const HeapCtx = struct {
        heads_buf: []const u8,
        row_bytes: usize,
        schema: []const ColSpec,
        offsets: []const usize,
        keys: []const SortKey,
        ling: bool,

        fn cmp(ctx: @This(), a: HeapEntry, b: HeapEntry) std.math.Order {
            const ao = a.run_idx * ctx.row_bytes;
            const bo = b.run_idx * ctx.row_bytes;
            const ord = compareRawRows(
                ctx.schema,
                ctx.offsets,
                ctx.keys,
                ctx.ling,
                ctx.heads_buf[ao .. ao + ctx.row_bytes],
                ctx.heads_buf[bo .. bo + ctx.row_bytes],
            );
            if (ord != .eq) return ord;
            // Tie-break by run index (then sequence) for strict stability.
            if (a.run_idx != b.run_idx) return std.math.order(a.run_idx, b.run_idx);
            return std.math.order(a.seq, b.seq);
        }
    };

    const hctx = HeapCtx{
        .heads_buf = heads_buf,
        .row_bytes = row_bytes,
        .schema = schema,
        .offsets = col_offsets,
        .keys = keys,
        .ling = linguistic,
    };

    var heap = std.PriorityQueue(HeapEntry, HeapCtx, HeapCtx.cmp).initContext(hctx);
    defer heap.deinit(allocator);

    for (0..k) |i| {
        const dst = heads_buf[i * row_bytes .. (i + 1) * row_bytes];
        if (try scanners[i].nextRawInto(dst)) {
            try heap.push(allocator, .{ .run_idx = i, .seq = 0 });
        }
    }

    var w = try out.writer();
    defer w.finish();

    const prev_buf = try allocator.alloc(u8, row_bytes);
    defer allocator.free(prev_buf);
    var has_prev = false;

    while (heap.pop()) |top| {
        const r = heads_buf[top.run_idx * row_bytes .. (top.run_idx + 1) * row_bytes];
        var emit = true;
        if (dedup and has_prev) {
            if (keysEqual(schema, col_offsets, keys, linguistic, prev_buf, r)) {
                emit = false;
                duplicates_dropped.* += 1;
            }
        }
        if (emit) {
            try w.appendRawRow(r);
            if (dedup) {
                @memcpy(prev_buf, r);
                has_prev = true;
            }
        }
        const next_dst = heads_buf[top.run_idx * row_bytes .. (top.run_idx + 1) * row_bytes];
        if (try scanners[top.run_idx].nextRawInto(next_dst)) {
            try heap.push(allocator, .{ .run_idx = top.run_idx, .seq = top.seq + 1 });
        }
    }

    return out;
}

test "external_sort nodupkey removes duplicates when input fills exactly one run" {
    const alloc = std.testing.allocator;
    const block_size = 4096;
    const total_budget = 1024 * 1024;
    var pool = try BufferPool.init(alloc, null, null, total_budget, block_size);
    defer pool.deinit();

    const schema = [_]ColSpec{ColSpec.num("key")};
    var input = try ColumnTable.init(alloc, &pool, &schema);
    defer input.deinit();
    var w = try input.writer();
    for (0..1000) |i| try w.appendRow(&.{.{ .num = @floatFromInt(i % 10) }});
    w.finish();

    // 1 MiB budget and 12 KB run budget on an 8-byte numeric row (plus a
    // 4-byte index) gives exactly 1000 rows per run, matching the input size.
    const res = try externalSort(alloc, &pool, &input, .{
        .keys = &.{.{ .col = 0 }},
        .nodupkey = true,
        .total_memory_budget = total_budget,
        .run_memory_budget = 12_000,
        .max_merge_fan_in = 4,
    });
    var out = res.table;
    defer out.deinit();
    try std.testing.expectEqual(@as(usize, 1), res.stats.runs_created);
    try std.testing.expectEqual(@as(usize, 0), res.stats.merge_passes);
    try std.testing.expectEqual(@as(usize, 10), out.row_count);
    try std.testing.expectEqual(@as(usize, 990), res.stats.duplicates_dropped);
}
