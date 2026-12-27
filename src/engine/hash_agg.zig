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
//!   memory is freed immediately before moving to the next partition. Emits
//!   `N`, `SUM`, `MEAN`, `MIN`, `MAX` for each requested numeric measure column,
//!   following SAS missing-value rules (missings are skipped; `N=0` produces `.`).

const std = @import("std");
const sas = @import("sas");
const Value = sas.Value;
const bp_mod = @import("buffer_pool.zig");
const ct_mod = @import("column_table.zig");
const BufferPool = bp_mod.BufferPool;
const ColumnTable = ct_mod.ColumnTable;
const ColSpec = ct_mod.ColSpec;

pub const Error = ct_mod.Error;

pub const AggOptions = struct {
    group_cols: []const usize,
    measure_cols: []const usize,
    num_partitions: usize = 32,
};

pub const AggStats = struct {
    rows_in: usize = 0,
    groups_out: usize = 0,
    partitions_used: usize = 0,
    max_partition_rows: usize = 0,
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

    // Pick partition count so open writers never exceed buffer pool capacity.
    // Each active writer pins 1 block per projected column.
    const max_open_parts = @max(@as(usize, 1), (pool.max_resident_blocks -| (n_proj + 2)) / @max(@as(usize, 1), n_proj));
    const n_parts = @min(@max(@as(usize, 1), opts.num_partitions), max_open_parts);
    stats.partitions_used = n_parts;

    // ── Phase 1: Hash-Partition Input ────────────────────────────────────────
    const partitions = try allocator.alloc(ColumnTable, n_parts);
    defer allocator.free(partitions);
    var parts_init: usize = 0;
    defer {
        for (partitions[0..parts_init]) |*p| p.deinit();
    }
    const writers = try allocator.alloc(ct_mod.TableWriter, n_parts);
    defer allocator.free(writers);
    var writers_open: usize = 0;
    defer {
        for (writers[0..writers_open]) |*w| w.finish();
    }

    for (0..n_parts) |p| {
        partitions[p] = try ColumnTable.init(allocator, pool, proj_schema);
        parts_init += 1;
        writers[p] = try partitions[p].writer();
        writers_open += 1;
    }

    {
        var scan = try input.scanner(allocator, proj_indices);
        defer scan.deinit();

        const raw_row = try allocator.alloc(u8, proj_bytes);
        defer allocator.free(raw_row);

        while (try scan.nextRawInto(raw_row)) {
            const h = hashKeyRow(key_schema, key_offsets, raw_row[0..key_bytes]);
            const pid = @as(usize, @intCast(h % n_parts));
            try writers[pid].appendRawRow(raw_row);
        }
    }

    // Close all partition writers so every block can freely spill to disk.
    for (0..writers_open) |p| writers[p].finish();
    writers_open = 0;

    // ── Phase 2: Aggregate Each Partition Independently ──────────────────────
    var out_writer = try out.writer();
    defer out_writer.finish();

    const out_raw = try allocator.alloc(u8, out.row_bytes);
    defer allocator.free(out_raw);
    const meas_vals_start = key_bytes;

    for (0..n_parts) |p| {
        const part = &partitions[p];
        if (part.row_count == 0) {
            part.discardBlocks();
            continue;
        }
        if (part.row_count > stats.max_partition_rows) {
            stats.max_partition_rows = part.row_count;
        }

        // Partition-local arena: freed completely as soon as this partition emits!
        var part_arena = std.heap.ArenaAllocator.init(allocator);
        defer part_arena.deinit();
        const pa = part_arena.allocator();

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

        const kctx = KeyCtx{ .schema = key_schema, .offsets = key_offsets };
        var map: std.HashMapUnmanaged([]const u8, []MeasureAcc, KeyCtx, std.hash_map.default_max_load_percentage) = .empty;
        var keys_order: std.ArrayList([]const u8) = .empty;

        var scan = try part.scanner(allocator, null);
        const raw_row = try allocator.alloc(u8, proj_bytes);
        defer allocator.free(raw_row);

        while (try scan.nextRawInto(raw_row)) {
            const kbytes = raw_row[0..key_bytes];
            const gop = try map.getOrPutContext(pa, kbytes, kctx);
            if (!gop.found_existing) {
                const owned_k = try pa.dupe(u8, kbytes);
                gop.key_ptr.* = owned_k;
                const accs = try pa.alloc(MeasureAcc, n_meas);
                for (accs) |*a| a.* = .{};
                gop.value_ptr.* = accs;
                try keys_order.append(pa, owned_k);
            }
            const accs = gop.value_ptr.*;
            for (0..n_meas) |m| {
                const off = meas_vals_start + m * 8;
                accs[m].update(ct_mod.readF64(raw_row[off .. off + 8]));
            }
        }
        scan.deinit();

        // Emit aggregated rows for this partition.
        for (keys_order.items) |kbytes| {
            @memcpy(out_raw[0..key_bytes], kbytes);
            const accs = map.getContext(kbytes, kctx).?;
            var pos = key_bytes;
            for (0..n_meas) |m| {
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
            try out_writer.appendRawRow(out_raw);
            stats.groups_out += 1;
        }

        // Immediately reclaim this partition's buffer-pool blocks & disk slots.
        part.discardBlocks();
    }

    return .{ .table = out, .stats = stats };
}
