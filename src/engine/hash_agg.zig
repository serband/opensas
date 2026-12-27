//! Out-of-core radix-partitioned hash aggregation (`PROC MEANS` / `PROC SQL GROUP BY`).
//!
//! Phase 1 (Partition):
//!   Streams only the projected key + measure columns from the input table,
//!   hashes each SAS group key (canonicalized so trailing blanks don't matter,
//!   `-0.0` equals `+0.0`, and `.A` stays distinct from `.`), and writes each
//!   row into one of `P` temporary `ColumnTable` partitions backed by `BufferPool`.
//!
//! Phase 2 (Per-Partition Aggregate):
//!   Processes one partition at a time into a partition-local hash table whose
//!   memory is freed immediately before moving to the next partition. The hash
//!   table, canonical keys, and accumulators are allocated through a strict
//!   `group_memory_budget`; if a partition does not fit, it is recursively
//!   re-partitioned with more hash bits and retried. A bucket that still cannot
//!   fit at the depth limit fails with `error.AggMemoryBudgetExceeded` rather
//!   than growing without bound. Emits `N`, `SUM`, `MEAN`, `MIN`, `MAX` for each
//!   requested numeric measure column, following SAS missing-value rules
//!   (missings are skipped; `N=0` produces `.`).

const std = @import("std");
const sas = @import("sas");
const Value = sas.Value;
const bp_mod = @import("buffer_pool.zig");
const ct_mod = @import("column_table.zig");
const BufferPool = bp_mod.BufferPool;
const ColumnTable = ct_mod.ColumnTable;
const ColSpec = ct_mod.ColSpec;

pub const Error = ct_mod.Error || error{AggMemoryBudgetExceeded};

/// Maximum recursion depth used to split an over-budget hash partition.
/// Each level consumes another slice of the 64-bit key hash; reaching the limit
/// is reported as an error instead of silently exceeding memory.
const repartition_depth_limit: usize = 8;

pub const AggOptions = struct {
    group_cols: []const usize,
    measure_cols: []const usize,
    num_partitions: usize = 32,
    /// Maximum live bytes for one partition's hash table, key copies, and
    /// accumulators. When zero, defaults to `pool.memory_limit / 4`
    /// (with a 64 KiB floor). The buffer pool budget remains separate.
    group_memory_budget: usize = 0,
};

pub const AggStats = struct {
    rows_in: usize = 0,
    groups_out: usize = 0,
    partitions_used: usize = 0,
    max_partition_rows: usize = 0,
    repartitions: usize = 0,
    max_repartition_depth: usize = 0,
    peak_groups_in_memory: usize = 0,
    peak_group_bytes: usize = 0,
};

const MeasureAcc = struct {
    count: u64 = 0,
    sum: f64 = 0,
    min: f64 = std.math.inf(f64),
    max: f64 = -std.math.inf(f64),

    fn update(self: *MeasureAcc, x: f64) void {
        if (std.math.isNan(x)) return; // SAS skips missing numerics
        self.count += 1;
        self.sum += x;
        if (x < self.min) self.min = x;
        if (x > self.max) self.max = x;
    }
};

/// Allocator wrapper that makes an arena's backing memory strictly budgeted.
/// A request beyond the limit records `exceeded` and returns null (which the
/// arena/HashMap surface as `error.OutOfMemory`); callers inspect the flag to
/// distinguish "partition too large" from a real host allocation failure.
const BudgetAllocator = struct {
    parent: std.mem.Allocator,
    limit: usize,
    used: usize = 0,
    exceeded: bool = false,

    fn allocator(self: *BudgetAllocator) std.mem.Allocator {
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

    fn fits(self: *BudgetAllocator, extra: usize) bool {
        if (extra > self.limit -| self.used) {
            self.exceeded = true;
            return false;
        }
        return true;
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        if (!self.fits(len)) return null;
        const ptr = self.parent.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.used += len;
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        if (new_len == memory.len) return true;
        if (new_len > memory.len) {
            const extra = new_len - memory.len;
            if (!self.fits(extra)) return false;
            if (!self.parent.rawResize(memory, alignment, new_len, ret_addr)) return false;
            self.used += extra;
            return true;
        }
        if (!self.parent.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.used -|= memory.len - new_len;
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const extra = new_len - memory.len;
            if (!self.fits(extra)) return null;
            const ptr = self.parent.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            self.used += extra;
            return ptr;
        }
        const ptr = self.parent.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.used -|= memory.len - new_len;
        return ptr;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(memory, alignment, ret_addr);
        self.used -|= memory.len;
    }
};

fn hashKeyRow(schema: []const ColSpec, offsets: []const usize, row: []const u8) u64 {
    var w = std.hash.Wyhash.init(0);
    for (schema, 0..) |col, i| {
        const cell = row[offsets[i] .. offsets[i] + col.width];
        switch (col.kind) {
            .num => {
                w.update(&[_]u8{0});
                const x = ct_mod.readF64(cell);
                if (std.math.isNan(x)) {
                    w.update(&[_]u8{Value.missingRank(x)});
                } else {
                    const norm: f64 = if (x == 0) 0 else x;
                    const bits: u64 = @bitCast(norm);
                    w.update(std.mem.asBytes(&bits));
                }
            },
            .char => {
                w.update(&[_]u8{1});
                w.update(ct_mod.trimTrailingSpaces(cell));
            },
        }
    }
    return w.final();
}

fn keysMatch(schema: []const ColSpec, offsets: []const usize, a: []const u8, b: []const u8) bool {
    for (schema, 0..) |col, i| {
        const sa = a[offsets[i] .. offsets[i] + col.width];
        const sb = b[offsets[i] .. offsets[i] + col.width];
        const ord = switch (col.kind) {
            .num => ct_mod.cmpNumF64(ct_mod.readF64(sa), ct_mod.readF64(sb)),
            .char => ct_mod.cmpCharBytes(sa, sb, false),
        };
        if (ord != .eq) return false;
    }
    return true;
}

const KeyCtx = struct {
    schema: []const ColSpec,
    offsets: []const usize,

    pub fn hash(ctx: @This(), k: []const u8) u64 {
        return hashKeyRow(ctx.schema, ctx.offsets, k);
    }

    pub fn eql(ctx: @This(), a: []const u8, b: []const u8) bool {
        return keysMatch(ctx.schema, ctx.offsets, a, b);
    }
};

fn mixHash(h: u64, depth: usize) u64 {
    var x = h ^ (@as(u64, @intCast(depth)) *% 0x9E37_79B9_7F4A_7C15);
    x ^= x >> 30;
    x *%= 0xBF58_476D_1CE4_E5B9;
    x ^= x >> 27;
    x *%= 0x94D0_49BB_1331_11EB;
    x ^= x >> 31;
    return x;
}

fn partitionIndex(h: u64, depth: usize, parts: usize) usize {
    return @intCast(mixHash(h, depth) % @as(u64, @intCast(parts)));
}

/// Output schema: `[group cols..., <m>_n, <m>_sum, <m>_mean, <m>_min, <m>_max...]`
pub fn buildOutputSchema(
    allocator: std.mem.Allocator,
    input_schema: []const ColSpec,
    opts: AggOptions,
) Error![]ColSpec {
    const out_len = opts.group_cols.len + opts.measure_cols.len * 5;
    const out = try allocator.alloc(ColSpec, out_len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |c| allocator.free(c.name);
        allocator.free(out);
    }

    for (opts.group_cols, 0..) |ci, i| {
        const c = input_schema[ci];
        out[i] = .{ .name = try allocator.dupe(u8, c.name), .kind = c.kind, .width = c.width };
        filled += 1;
    }
    var pos = opts.group_cols.len;
    const suffixes = [_][]const u8{ "_n", "_sum", "_mean", "_min", "_max" };
    for (opts.measure_cols) |ci| {
        const mname = input_schema[ci].name;
        for (suffixes) |sfx| {
            const name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ mname, sfx });
            out[pos] = ColSpec.num(name);
            pos += 1;
            filled += 1;
        }
    }
    return out;
}

pub fn freeSchema(allocator: std.mem.Allocator, schema: []ColSpec) void {
    for (schema) |c| allocator.free(c.name);
    allocator.free(schema);
}

/// State shared by the initial partition pass and any recursive re-partitioning.
const AggRun = struct {
    allocator: std.mem.Allocator,
    pool: *BufferPool,
    out: *ColumnTable,
    out_writer: *ct_mod.TableWriter,
    opts: AggOptions,
    proj_schema: []const ColSpec,
    proj_bytes: usize,
    key_schema: []const ColSpec,
    key_offsets: []const usize,
    key_bytes: usize,
    n_meas: usize,
    group_budget: usize,
    max_partitions: usize,
    stats: *AggStats,

    /// Stream `source` into `child_count` fresh `ColumnTable` partitions.
    fn partitionRows(
        self: *AggRun,
        source: *const ColumnTable,
        scan_cols: ?[]const usize,
        child_count: usize,
        depth: usize,
    ) Error![]ColumnTable {
        const children = try self.allocator.alloc(ColumnTable, child_count);
        var init_count: usize = 0;
        errdefer {
            for (children[0..init_count]) |*c| c.deinit();
            self.allocator.free(children);
        }
        for (0..child_count) |i| {
            children[i] = try ColumnTable.init(self.allocator, self.pool, self.proj_schema);
            init_count += 1;
        }

        const writers = try self.allocator.alloc(ct_mod.TableWriter, child_count);
        defer self.allocator.free(writers);
        var writers_open: usize = 0;
        defer {
            for (writers[0..writers_open]) |*w| w.finish();
        }
        for (0..child_count) |i| {
            writers[i] = try children[i].writer();
            writers_open += 1;
        }

        var scan = try source.scanner(self.allocator, scan_cols);
        defer scan.deinit();

        const raw_row = try self.allocator.alloc(u8, self.proj_bytes);
        defer self.allocator.free(raw_row);

        while (try scan.nextRawInto(raw_row)) {
            const h = hashKeyRow(self.key_schema, self.key_offsets, raw_row[0..self.key_bytes]);
            const pid = partitionIndex(h, depth, child_count);
            try writers[pid].appendRawRow(raw_row);
        }

        // Close all partition writers so every block can freely spill to disk.
        for (0..writers_open) |p| writers[p].finish();
        writers_open = 0;

        return children;
    }

    fn splitPartition(self: *AggRun, part: *ColumnTable, depth: usize) Error![]ColumnTable {
        if (depth >= repartition_depth_limit) return error.AggMemoryBudgetExceeded;
        const child_count = @min(@max(self.opts.num_partitions, 2), self.max_partitions);
        if (child_count < 2) return error.AggMemoryBudgetExceeded;

        const children = try self.partitionRows(part, null, child_count, depth + 1);
        // The parent rows now live only in the child partitions.
        part.discardBlocks();
        self.stats.repartitions += 1;
        return children;
    }

    fn runPartition(self: *AggRun, part: *ColumnTable, depth: usize) Error!void {
        if (part.row_count == 0) {
            part.discardBlocks();
            return;
        }
        if (part.row_count > self.stats.max_partition_rows) {
            self.stats.max_partition_rows = part.row_count;
        }
        if (depth > self.stats.max_repartition_depth) {
            self.stats.max_repartition_depth = depth;
        }

        if (try self.aggregateOne(part)) {
            part.discardBlocks();
            return;
        }

        const children = try self.splitPartition(part, depth);
        defer {
            for (children) |*c| c.deinit();
            self.allocator.free(children);
        }
        for (children) |*c| try self.runPartition(c, depth + 1);
    }

    /// Returns `true` when the partition was fully aggregated. Returns `false`
    /// (without emitting any rows) when its hash state would exceed the budget,
    /// signalling the caller to split the partition further.
    fn aggregateOne(self: *AggRun, part: *ColumnTable) Error!bool {
        var budget = BudgetAllocator{ .parent = self.allocator, .limit = self.group_budget };
        var arena = std.heap.ArenaAllocator.init(budget.allocator());
        defer arena.deinit();
        defer {
            if (budget.used > self.stats.peak_group_bytes) {
                self.stats.peak_group_bytes = budget.used;
            }
        }
        const pa = arena.allocator();

        const kctx = KeyCtx{ .schema = self.key_schema, .offsets = self.key_offsets };
        var map: std.HashMapUnmanaged([]const u8, []MeasureAcc, KeyCtx, std.hash_map.default_max_load_percentage) = .empty;
        var keys_order: std.ArrayList([]const u8) = .empty;

        var scan = try part.scanner(self.allocator, null);
        defer scan.deinit();
        const raw_row = try self.allocator.alloc(u8, self.proj_bytes);
        defer self.allocator.free(raw_row);

        while (try scan.nextRawInto(raw_row)) {
            const kbytes = raw_row[0..self.key_bytes];
            const gop = map.getOrPutContext(pa, kbytes, kctx) catch |err| {
                if (budget.exceeded) return false;
                return err;
            };
            if (!gop.found_existing) {
                const owned_k = pa.dupe(u8, kbytes) catch |err| {
                    if (budget.exceeded) return false;
                    return err;
                };
                gop.key_ptr.* = owned_k;
                const accs = pa.alloc(MeasureAcc, self.n_meas) catch |err| {
                    if (budget.exceeded) return false;
                    return err;
                };
                for (accs) |*acc| acc.* = .{};
                gop.value_ptr.* = accs;
                keys_order.append(pa, owned_k) catch |err| {
                    if (budget.exceeded) return false;
                    return err;
                };
            }
            const accs = gop.value_ptr.*;
            for (0..self.n_meas) |m| {
                const off = self.key_bytes + m * 8;
                accs[m].update(ct_mod.readF64(raw_row[off .. off + 8]));
            }
        }

        if (map.count() > self.stats.peak_groups_in_memory) {
            self.stats.peak_groups_in_memory = map.count();
        }

        // Release the input pins before emitting rows so the output writer can
        // pin its active blocks; the map is complete, so no more budgeted
        // allocations are needed.
        scan.releasePins();
        const out_raw = try self.allocator.alloc(u8, self.out.row_bytes);
        defer self.allocator.free(out_raw);

        for (keys_order.items) |kbytes| {
            @memcpy(out_raw[0..self.key_bytes], kbytes);
            const accs = map.getContext(kbytes, kctx).?;
            var pos = self.key_bytes;
            for (0..self.n_meas) |m| {
                const a = accs[m];
                const cnt: f64 = @floatFromInt(a.count);
                const sum: f64 = if (a.count > 0) a.sum else std.math.nan(f64);
                const mean: f64 = if (a.count > 0) a.sum / cnt else std.math.nan(f64);
                const mn: f64 = if (a.count > 0) a.min else std.math.nan(f64);
                const mx: f64 = if (a.count > 0) a.max else std.math.nan(f64);
                ct_mod.writeF64(out_raw[pos .. pos + 8], cnt);
                ct_mod.writeF64(out_raw[pos + 8 .. pos + 16], sum);
                ct_mod.writeF64(out_raw[pos + 16 .. pos + 24], mean);
                ct_mod.writeF64(out_raw[pos + 24 .. pos + 32], mn);
                ct_mod.writeF64(out_raw[pos + 32 .. pos + 40], mx);
                pos += 40;
            }
            try self.out_writer.appendRawRow(out_raw);
            self.stats.groups_out += 1;
        }
        return true;
    }
};

pub fn hashAggregate(
    allocator: std.mem.Allocator,
    pool: *BufferPool,
    input: *const ColumnTable,
    opts: AggOptions,
) Error!struct { table: ColumnTable, stats: AggStats } {
    var stats = AggStats{ .rows_in = input.row_count };

    const out_schema = try buildOutputSchema(allocator, input.schema, opts);
    defer freeSchema(allocator, out_schema);

    var out = try ColumnTable.init(allocator, pool, out_schema);
    errdefer out.deinit();

    if (input.row_count == 0) {
        return .{ .table = out, .stats = stats };
    }

    const n_keys = opts.group_cols.len;
    const n_meas = opts.measure_cols.len;
    const n_proj = n_keys + n_meas;

    // Projected schema: [key cols..., measure cols...]
    const proj_indices = try allocator.alloc(usize, n_proj);
    defer allocator.free(proj_indices);
    const proj_schema = try allocator.alloc(ColSpec, n_proj);
    defer allocator.free(proj_schema);
    const proj_offsets = try allocator.alloc(usize, n_proj);
    defer allocator.free(proj_offsets);

    var key_bytes: usize = 0;
    var proj_bytes: usize = 0;
    for (opts.group_cols, 0..) |ci, i| {
        proj_indices[i] = ci;
        proj_schema[i] = input.schema[ci];
        proj_offsets[i] = proj_bytes;
        proj_bytes += input.schema[ci].width;
        key_bytes += input.schema[ci].width;
    }
    for (opts.measure_cols, 0..) |ci, i| {
        const pi = n_keys + i;
        proj_indices[pi] = ci;
        proj_schema[pi] = input.schema[ci];
        proj_offsets[pi] = proj_bytes;
        proj_bytes += input.schema[ci].width;
    }

    const key_schema = proj_schema[0..n_keys];
    const key_offsets = proj_offsets[0..n_keys];

    // Pick partition counts so the output writer, parent scanner, and all open
    // child writers fit in the buffer pool at the same time. The output writer
    // stays open for the whole aggregation pass, so reserve its columns during
    // recursive re-partitioning even though it pins no blocks yet during the
    // initial partition pass.
    const n_out_cols = n_keys + n_meas * 5;
    const reserved_blocks = n_proj + n_out_cols;
    const max_open_parts = if (n_proj == 0 or pool.max_resident_blocks <= reserved_blocks)
        1
    else
        @max(@as(usize, 1), (pool.max_resident_blocks - reserved_blocks) / n_proj);
    const n_parts = @min(@max(@as(usize, 1), opts.num_partitions), max_open_parts);
    stats.partitions_used = n_parts;

    const group_budget = if (opts.group_memory_budget > 0)
        opts.group_memory_budget
    else
        @max(@as(usize, 64 * 1024), pool.memory_limit / 4);

    // One writer stays open for the whole pass so all rows pack densely into
    // the output blocks (a fresh writer would restart at row zero of a new
    // block and leave gaps the sequential scanner would read as missing).
    var out_writer = try out.writer();
    defer out_writer.finish();

    var run = AggRun{
        .allocator = allocator,
        .pool = pool,
        .out = &out,
        .out_writer = &out_writer,
        .opts = opts,
        .proj_schema = proj_schema,
        .proj_bytes = proj_bytes,
        .key_schema = key_schema,
        .key_offsets = key_offsets,
        .key_bytes = key_bytes,
        .n_meas = n_meas,
        .group_budget = group_budget,
        .max_partitions = max_open_parts,
        .stats = &stats,
    };

    // ── Phase 1: Hash-Partition Input ────────────────────────────────────────
    const partitions = try run.partitionRows(input, proj_indices, n_parts, 0);
    defer {
        for (partitions) |*p| p.deinit();
        allocator.free(partitions);
    }

    // ── Phase 2: Aggregate Each Partition (recursively splitting if needed) ──
    for (partitions) |*part| {
        try run.runPartition(part, 0);
    }

    return .{ .table = out, .stats = stats };
}
