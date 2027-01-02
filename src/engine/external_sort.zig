//! Out-of-core K-way external merge sort matching SAS 9.4 ordering rules.
//!
//! Phase 1 (Run Generation):
//!   Streams fixed-stride rows from the input `ColumnTable` into a bounded
//!   in-memory run buffer, sorts row indices stably with exact SAS comparison
//!   (`._ < . < .A .. .Z < real numbers`, blank-padded chars, optional
//!   `SORTSEQ=LINGUISTIC` case-fold), and writes each sorted run back into a
//!   continuous file range for packed native runs, or a temporary
//!   `ColumnTable` backed by the `BufferPool` for columnar runs.
//!
//! Phase 2 (K-Way Merge, multi-pass when needed):
//!   Repeatedly merges up to `fan_in` runs using a min-heap (tie-breaking on
//!   `(run_index, row_in_run)` so equal keys stay strictly stable). Each merged
//!   batch immediately discards its input runs' blocks to reclaim RAM and disk
//!   spill slots. Optional `NODUPKEY` removes duplicate keys on the final pass.

const std = @import("std");
const cancel = @import("cancel.zig");
const run_sort = @import("run_sort.zig");
const bp_mod = @import("buffer_pool.zig");
const ct_mod = @import("column_table.zig");
const BufferPool = bp_mod.BufferPool;
const ColumnTable = ct_mod.ColumnTable;
const ColSpec = ct_mod.ColSpec;

pub const Error = ct_mod.Error || error{ QueryCanceled, WorkerUnavailable };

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
    /// Spill packed records together when the entire row fits one block.
    /// Comparison and deduplication always use the original column schema.
    packed_runs: bool = false,
    /// The caller owns an empty, private spill file for this sort.
    sequential_runs: bool = false,
    /// The enclosing operator owns the optional helper reservation.
    worker_budget: ?*@import("budget.zig").Budget = null,
};

pub const SortStats = struct {
    runs_created: usize = 0,
    parallel_runs: usize = 0,
    worker_bytes: usize = 0,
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

pub fn compareRawRows(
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

// Match proc.sameKey: SORTSEQ controls the ordering, while NODUPKEY
// compares adjacent stored values without folding their case.
fn keysEqual(
    schema: []const ColSpec,
    offsets: []const usize,
    keys: []const SortKey,
    a: []const u8,
    b: []const u8,
) bool {
    return compareRawRows(schema, offsets, keys, false, a, b) == .eq;
}

/// Reserve merge heads and a previous row before choosing a block size.
/// Otherwise a budget exactly divisible by the preferred block size can
/// reject a sort which would fit with smaller blocks.
pub fn chooseBlockSize(limit: usize, preferred: usize, ncols: usize, widest: usize, row_bytes: usize) !usize {
    if (ncols > (std.math.maxInt(usize) - 3) / 3 or widest > std.math.maxInt(usize) - 7 or
        preferred > std.math.maxInt(usize) - 7) return error.MemoryBudgetTooSmall;
    const min_blocks = @max(ncols * 3, ncols * 2 + 3);
    const reserve = std.math.mul(usize, row_bytes +| @sizeOf(u32), 3) catch return error.MemoryBudgetTooSmall;
    const available = (limit -| reserve) / min_blocks;
    const minimum = std.mem.alignForward(usize, @max(@as(usize, 4096), widest), 8);
    if (available < minimum) return error.MemoryBudgetTooSmall;
    var size = @max(minimum, std.mem.alignForward(usize, preferred, 8));
    while (size > available) size = @max(minimum, std.mem.alignForward(usize, size / 2, 8));
    return size;
}

test "block choice leaves room for merge heads at an exact block boundary" {
    try std.testing.expectEqual(32768, try chooseBlockSize(320 * 1024, 65536, 1, 8, 8));
    try std.testing.expectEqual(4096, try chooseBlockSize(5 * 4096 + 36, 65536, 1, 8, 8));
    try std.testing.expectError(error.MemoryBudgetTooSmall, chooseBlockSize(5 * 4096 + 35, 65536, 1, 8, 8));
}

pub const SortResult = struct { table: ColumnTable, stats: SortStats };

/// Sort `input` into a newly returned `ColumnTable` owned by the caller.
pub fn externalSort(
    allocator: std.mem.Allocator,
    pool: *BufferPool,
    input: *const ColumnTable,
    opts: SortOptions,
) Error!SortResult {
    if (input.row_count == 0)
        return .{ .table = try ColumnTable.init(allocator, pool, input.schema), .stats = .{} };
    var scan = try input.scanner(allocator, null);
    defer scan.deinit();
    var out = try ColumnTable.init(allocator, pool, input.schema);
    errdefer out.deinit();
    var writer = try out.writer();
    defer writer.finish();
    const stats = try sortRows(allocator, pool, input.schema, &scan, &writer, opts);
    return .{ .table = out, .stats = stats };
}

/// Read packed rows directly into the sort buffer. The source supplies
/// nextRawInto and finishIfExhausted, including for files without row counts.
/// Only intermediate runs use temporary tables. The last pass goes directly
/// to the caller's appendRawRow, which can write a file or a ColumnTable.
pub fn sortRows(
    allocator: std.mem.Allocator,
    pool: *BufferPool,
    schema: []const ColSpec,
    scan: anytype,
    destination: anytype,
    opts: SortOptions,
) !SortStats {
    var stats = SortStats{};
    const orig_pool_limit = pool.memory_limit;
    defer pool.setMemoryLimit(orig_pool_limit) catch {};

    const row_bytes = try ct_mod.rowByteWidth(schema);
    const packed_schema = [_]ColSpec{ColSpec.char("", row_bytes)};
    const run_schema: []const ColSpec = if (opts.packed_runs and row_bytes <= pool.block_size) &packed_schema else schema;
    const ncols = run_schema.len;
    const sequential = opts.sequential_runs;
    if (sequential and (pool.spill_file == null or pool.blocks.items.len != 0 or row_bytes > pool.block_size)) return error.SchemaMismatch;
    if (schema.len == 0) return error.SchemaMismatch;
    const col_offsets = try computeColOffsets(allocator, schema);
    defer allocator.free(col_offsets);

    // Reserve enough pool budget for input scanner + output writer (2 blocks per col).
    const min_pool_bytes = @max(@as(usize, 4) * pool.block_size, (ncols * 2 + 2) * pool.block_size);
    const desired_run = @min(opts.run_memory_budget, if (opts.total_memory_budget > min_pool_bytes) opts.total_memory_budget - min_pool_bytes else 0);
    const bytes_per_entry = std.math.add(usize, row_bytes, @sizeOf(u32)) catch return error.OutOfBufferMemory;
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
    var consumed: usize = 0;
    defer {
        for (runs.items[consumed..]) |*r| r.deinit();
        runs.deinit(allocator);
    }

    // ── Phase 1: Sorted Run Generation ───────────────────────────────────────
    {
        const run_buf = try allocator.alloc(u8, max_rows_per_run * row_bytes);
        defer allocator.free(run_buf);
        const indices = try allocator.alloc(u32, max_rows_per_run);
        defer allocator.free(indices);

        var disk = RunWriter{ .pool = pool };
        defer if (disk.buf.len != 0) allocator.free(disk.buf);

        var worker = run_sort.Worker{};
        defer worker.stop();
        const ctx = run_sort.Context{
            .buf = run_buf,
            .row_bytes = row_bytes,
            .schema = schema,
            .offsets = col_offsets,
            .keys = opts.keys,
            .ling = opts.linguistic,
        };

        while (true) {
            var n: usize = 0;
            while (n < max_rows_per_run) {
                if (n % 1024 == 0) try cancel.check(.sort_run);
                const dst = run_buf[n * row_bytes .. (n + 1) * row_bytes];
                if (!try scan.nextRawInto(dst)) break;
                indices[n] = @intCast(n);
                n += 1;
            }
            if (n == 0) break;
            stats.rows_in += n;

            if (sequential and stats.runs_created == 0 and n >= run_sort.minimum_rows) {
                if (opts.worker_budget) |budget| try worker.start(budget, pool.io.?, pool.block_size);
            }
            var ordered = try worker.order(ctx, indices[0..n], &stats);

            try cancel.check(.sort_run);
            // Even an exactly full first run can be the only one.
            const exhausted = try scan.finishIfExhausted();
            stats.runs_created += 1;
            if (exhausted) worker.stop();
            if (exhausted and stats.runs_created == 1) {
                var prev: ?[]const u8 = null;
                var i: usize = 0;
                while (ordered.next()) |idx| : (i += 1) {
                    if (i % 1024 == 0) try cancel.check(.sort_run);
                    const row = run_buf[@as(usize, idx) * row_bytes ..][0..row_bytes];
                    if (opts.nodupkey and prev != null and keysEqual(schema, col_offsets, opts.keys, prev.?, row)) {
                        stats.duplicates_dropped += 1;
                        continue;
                    }
                    try destination.appendRawRow(row);
                    prev = row;
                }
                stats.rows_out = stats.rows_in - stats.duplicates_dropped;
                return stats;
            }

            if (sequential) {
                if (disk.buf.len == 0) disk.buf = try allocator.alloc(u8, pool.block_size);
                var i: usize = 0;
                while (ordered.next()) |idx| : (i += 1) {
                    if (i % 1024 == 0) try cancel.check(.sort_run);
                    try disk.appendRawRow(run_buf[@as(usize, idx) * row_bytes ..][0..row_bytes]);
                }
                if (exhausted) break;
                continue;
            }

            var run_tbl = try ColumnTable.init(allocator, pool, run_schema);
            errdefer run_tbl.deinit();
            var w = try run_tbl.writer();
            defer w.finish();
            for (indices[0..n]) |idx|
                try w.appendRawRow(run_buf[@as(usize, idx) * row_bytes ..][0..row_bytes]);
            try runs.append(allocator, run_tbl);
            if (exhausted) break;
        }
        if (sequential) try disk.flush();
    }

    if (stats.rows_in == 0) return stats;
    try pool.setMemoryLimit(orig_pool_limit);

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

    if (sequential) {
        try mergeRanges(allocator, pool, schema, col_offsets, opts, &stats, max_rows_per_run, fan_in, destination);
        stats.rows_out = stats.rows_in - stats.duplicates_dropped;
        return stats;
    }

    while (runs.items.len > fan_in) {
        stats.merge_passes += 1;
        var next_runs: std.ArrayList(ColumnTable) = .empty;
        errdefer {
            for (next_runs.items) |*r| r.deinit();
            next_runs.deinit(allocator);
        }
        // Transfer each batch exactly once, even if a later read/write fails.
        while (consumed < runs.items.len) {
            const end = @min(consumed + fan_in, runs.items.len);
            const batch = runs.items[consumed..end];
            if (batch.len == 1) {
                try next_runs.append(allocator, batch[0]);
            } else {
                var merged = try ColumnTable.init(allocator, pool, run_schema);
                errdefer merged.deinit();
                var w = try merged.writer();
                defer w.finish();
                try mergeBatch(allocator, batch, schema, col_offsets, opts, false, &stats, &w);
                try next_runs.append(allocator, merged);
                for (batch) |*r| r.deinit();
            }
            consumed = end;
        }
        runs.deinit(allocator);
        runs = next_runs;
        consumed = 0;
    }

    stats.merge_passes += 1;
    try mergeBatch(allocator, runs.items, schema, col_offsets, opts, opts.nodupkey, &stats, destination);
    stats.rows_out = stats.rows_in - stats.duplicates_dropped;
    return stats;
}

// Runs have equal lengths except for the last one. Derive each range
// from its position, so no block or run directory grows with row count.
// Two alternating regions of the same anonymous file suffice for any
// number of passes. The final merge goes directly to the caller.
const RunWriter = struct {
    pool: *BufferPool,
    buf: []u8 = &.{},
    used: usize = 0,
    offset: u64 = 0,

    fn appendRawRow(self: *RunWriter, raw: []const u8) !void {
        if (self.buf.len - self.used < raw.len) try self.flush();
        @memcpy(self.buf[self.used..][0..raw.len], raw);
        self.used += raw.len;
    }

    fn flush(self: *RunWriter) !void {
        if (self.used == 0) return;
        const pool = self.pool;
        const end = std.math.add(u64, self.offset, self.used) catch return error.SpillIoError;
        pool.spill_file.?.writePositionalAll(pool.io.?, self.buf[0..self.used], self.offset) catch return error.SpillIoError;
        self.offset = end;
        pool.stats.spills_to_disk += 1;
        pool.stats.bytes_written_disk += self.used;
        pool.stats.spill_file_high_water_bytes = @max(pool.stats.spill_file_high_water_bytes, end);
        self.used = 0;
    }
};

const RunReader = struct {
    pool: *BufferPool,
    buf: []u8,
    offset: u64,
    left: usize,
    pending: []const u8 = &.{},

    fn nextRawInto(self: *RunReader, raw: []u8) !bool {
        if (self.pending.len == 0) {
            if (self.left == 0) return false;
            const rows = @min(self.left, self.buf.len / raw.len);
            const buf = self.buf[0 .. rows * raw.len];
            const pool = self.pool;
            const got = pool.spill_file.?.readPositionalAll(pool.io.?, buf, self.offset) catch return error.SpillIoError;
            if (got != buf.len) return error.SpillIoError;
            pool.stats.bytes_read_disk += got;
            pool.stats.reloads_from_disk += 1;
            self.offset += got;
            self.left -= rows;
            self.pending = buf;
        }
        @memcpy(raw, self.pending[0..raw.len]);
        self.pending = self.pending[raw.len..];
        return true;
    }
};

fn mergeRanges(a: std.mem.Allocator, pool: *BufferPool, schema: []const ColSpec, offsets: []const usize, opts: SortOptions, stats: *SortStats, run_len: usize, fan_in: usize, destination: anytype) !void {
    const width = try ct_mod.rowByteWidth(schema);
    const extent = std.math.mul(u64, width, stats.rows_in) catch return error.SpillIoError;
    if (extent > std.math.maxInt(u64) / 2) return error.SpillIoError;
    const k = @min(fan_in, stats.runs_created);
    const readers = try a.alloc(RunReader, k);
    defer a.free(readers);
    const pages = try a.alloc(u8, (k + 1) * pool.block_size);
    defer a.free(pages);
    pool.stats.peak_resident_bytes = @max(pool.stats.peak_resident_bytes, pages.len);
    var input: u64 = 0;
    var length = run_len;
    while (true) {
        stats.merge_passes += 1;
        const next_length = length *| k;
        const last = next_length >= stats.rows_in;
        var writer = RunWriter{ .pool = pool, .buf = pages[k * pool.block_size ..], .offset = extent - input };
        var start: usize = 0;
        while (start < stats.rows_in) {
            var n: usize = 0;
            while (n < k and start < stats.rows_in) : (n += 1) {
                const rows = @min(length, stats.rows_in - start);
                readers[n] = .{
                    .pool = pool,
                    .buf = pages[n * pool.block_size ..][0..pool.block_size],
                    .offset = input + start * width,
                    .left = rows,
                };
                start += rows;
            }
            if (last) return mergeScanners(a, readers[0..n], schema, offsets, opts, opts.nodupkey, stats, destination);
            try mergeScanners(a, readers[0..n], schema, offsets, opts, false, stats, &writer);
        }
        try writer.flush();
        if (writer.offset != extent - input + extent) return error.SpillIoError;
        input = extent - input;
        length = next_length;
    }
}

fn mergeBatch(
    allocator: std.mem.Allocator,
    batch: []ColumnTable,
    schema: []const ColSpec,
    col_offsets: []const usize,
    opts: SortOptions,
    dedup: bool,
    stats: *SortStats,
    destination: anytype,
) !void {
    const k = batch.len;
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

    try mergeScanners(allocator, scanners, schema, col_offsets, opts, dedup, stats, destination);
}

fn mergeScanners(allocator: std.mem.Allocator, scanners: anytype, schema: []const ColSpec, col_offsets: []const usize, opts: SortOptions, dedup: bool, stats: *SortStats, destination: anytype) !void {
    const k = scanners.len;
    const row_bytes = try ct_mod.rowByteWidth(schema);
    const keys = opts.keys;
    const linguistic = opts.linguistic;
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

    const prev_buf = try allocator.alloc(u8, if (dedup) row_bytes else 0);
    defer allocator.free(prev_buf);
    var has_prev = false;

    var since_check: usize = 0;
    while (heap.pop()) |top| {
        if (since_check % 256 == 0) try cancel.check(.merge);
        since_check += 1;
        const r = heads_buf[top.run_idx * row_bytes .. (top.run_idx + 1) * row_bytes];
        var emit = true;
        if (dedup and has_prev) {
            if (keysEqual(schema, col_offsets, keys, prev_buf, r)) {
                emit = false;
                stats.duplicates_dropped += 1;
            }
        }
        if (emit) {
            try destination.appendRawRow(r);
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

test "NODUPKEY uses exact adjacent keys under linguistic ordering in both sort phases" {
    const t = std.testing;
    var pool = try BufferPool.init(t.allocator, null, null, 1024 * 1024, 4096);
    defer pool.deinit();
    const schema = [_]ColSpec{ColSpec.char("key", 1)};
    var input = try ColumnTable.init(t.allocator, &pool, &schema);
    defer input.deinit();
    var w = try input.writer();
    for ([_][]const u8{ "B", "a", "A", "A", "b", "b" }) |s| try w.appendRow(&.{.{ .str = s }});
    w.finish();

    for ([_]usize{ 1024, 10 }) |budget| {
        const res = try externalSort(t.allocator, &pool, &input, .{
            .keys = &.{.{ .col = 0 }},
            .linguistic = true,
            .nodupkey = true,
            .total_memory_budget = 1024 * 1024,
            .run_memory_budget = budget,
            .max_merge_fan_in = 2,
        });
        var out = res.table;
        defer out.deinit();
        try t.expectEqual(budget == 10, res.stats.merge_passes > 0);
        try t.expectEqual(2, res.stats.duplicates_dropped);
        var scan = try out.scanner(t.allocator, null);
        defer scan.deinit();
        var row: [1]u8 = undefined;
        for ("aABb") |key| {
            try t.expect(try scan.nextRawInto(&row));
            try t.expectEqual(key, row[0]);
        }
        try t.expect(!try scan.nextRawInto(&row));
    }
}

test "concurrent halves preserve the first ordinal across uneven two-way disk merges" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const t = std.testing;
    const Budget = @import("budget.zig").Budget;
    const rows = 7 * 1025 + 13;
    const Input = struct {
        i: usize = 0,

        pub fn finishIfExhausted(self: *@This()) !bool {
            return self.i == rows;
        }

        pub fn nextRawInto(self: *@This(), dst: []u8) !bool {
            if (try self.finishIfExhausted()) return false;
            ct_mod.writeF64(dst, @floatFromInt(self.i % 17));
            ct_mod.writeF64(dst[8..], @floatFromInt(self.i));
            self.i += 1;
            return true;
        }
    };
    const Output = struct {
        dedup: bool,
        key: usize = 0,
        id: usize = 0,
        budget: *Budget,

        pub fn appendRawRow(self: *@This(), row: []const u8) !void {
            // The helper reservation must be gone before the final merge.
            try t.expect(self.budget.used < 96 * 1024);
            try t.expectEqual(@as(f64, @floatFromInt(self.key)), ct_mod.readF64(row));
            try t.expectEqual(@as(f64, @floatFromInt(self.id)), ct_mod.readF64(row[8..]));
            self.id += 17;
            if (self.dedup or self.id >= rows) {
                self.key += 1;
                self.id = self.key;
            }
        }
    };
    const schema = [_]ColSpec{ ColSpec.num("k"), ColSpec.num("id") };
    const Mode = enum { serial, tight, parallel, dedup, cancel_worker, cancel_merge };
    for ([_]Mode{ .serial, .tight, .parallel, .dedup, .cancel_worker, .cancel_merge }) |mode| {
        const tight = mode == .tight;
        const dedup = mode == .dedup;
        const limit = 96 * 1024 + if (tight) @as(usize, 0) else run_sort.Worker.bytes;
        var budget = Budget{ .parent = t.allocator, .limit = limit };
        verify: {
            var pool = try bp_mod.BufferPool.initAuto(budget.allocator(), t.io, limit, 4096);
            defer pool.deinit();
            var input = Input{};
            var output = Output{ .budget = &budget, .dedup = dedup };
            var token = cancel.Token{ .at = switch (mode) {
                .cancel_worker => .sort_worker,
                .cancel_merge => .merge,
                else => null,
            }, .skip = 1 };
            const prior = cancel.bind(&token);
            defer _ = cancel.bind(prior);
            const result = sortRows(budget.allocator(), &pool, &schema, &input, &output, .{
                .keys = &.{.{ .col = 0 }},
                .nodupkey = dedup,
                .total_memory_budget = limit,
                .run_memory_budget = 1025 * 20,
                .max_merge_fan_in = 2,
                .packed_runs = true,
                .sequential_runs = true,
                .worker_budget = if (mode == .serial) null else &budget,
            });
            try t.expect(!budget.exceeded and budget.peak <= limit);
            if (token.at != null) {
                try t.expectError(error.QueryCanceled, result);
                try t.expect(token.requested() and pool.stats.bytes_written_disk > 0);
                try t.expectEqual(0, output.key);
                try t.expectEqual(0, output.id);
                break :verify;
            }
            const stats = try result;
            const concurrent = mode == .parallel or dedup;
            try t.expectEqual(@as(usize, if (concurrent) 7 else 0), stats.parallel_runs);
            try t.expectEqual(@as(usize, if (concurrent) run_sort.Worker.bytes else 0), stats.worker_bytes);
            if (concurrent) try t.expect(budget.peak >= run_sort.Worker.bytes + 1025 * 20);
            try t.expectEqual(8, stats.runs_created);
            try t.expectEqual(3, stats.merge_passes);
            try t.expectEqual(17, output.key);
            try t.expectEqual(@as(usize, if (dedup) 17 else rows), stats.rows_out);
            try t.expectEqual(pool.stats.bytes_written_disk, pool.stats.bytes_read_disk);
        }
        try t.expectEqual(0, budget.used);
    }
}
