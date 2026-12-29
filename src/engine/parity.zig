//! Direct cell-for-cell parity checks comparing the out-of-core engine against
//! OpenSAS's real `proc.runSort`, `sql.run`, and `proc.runMeans`.
//!
//! Populates the exact same synthetic dataset (with duplicate keys, mixed-case
//! strings, trailing-blank equivalence, all SAS special missing classes, and an
//! all-missing group) into both a `sas.dataset.Dataset` and a disk-spilling
//! `ColumnTable` under a tight memory budget, then diffs every output cell.

const std = @import("std");
const Value = @import("../value.zig").Value;
const Dataset = @import("../dataset.zig").Dataset;
const Library = @import("../exec.zig").Library;
const diag = @import("../diag.zig");
const proc = @import("../proc.zig");
const sql = @import("../sql.zig");
const lexer = @import("../lexer.zig");
const bp_mod = @import("buffer_pool.zig");
const ct_mod = @import("column_table.zig");
const sort_mod = @import("external_sort.zig");
const agg_mod = @import("hash_agg.zig");
const BufferPool = bp_mod.BufferPool;
const ColumnTable = ct_mod.ColumnTable;
const ColSpec = ct_mod.ColSpec;

pub const CheckResult = struct {
    name: []const u8,
    rows_compared: usize,
    diffs: usize,
    runs_or_parts: usize,
    note: []const u8 = "",
};

pub const ParityReport = struct {
    checks: [5]CheckResult,

    pub fn allPassed(self: *const ParityReport) bool {
        for (self.checks) |c| {
            if (c.diffs != 0) return false;
        }
        return true;
    }
};

fn trimEnd(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, " ");
}

fn valuesEqualStrict(a: Value, b: Value) bool {
    return switch (a) {
        .num => |xa| switch (b) {
            .num => |xb| {
                const am = std.math.isNan(xa);
                const bm = std.math.isNan(xb);
                if (am and bm) return Value.missingChar(xa) == Value.missingChar(xb);
                if (am or bm) return false;
                if (xa == xb) return true;
                const scale = @max(@as(f64, 1.0), @max(@abs(xa), @abs(xb)));
                return @abs(xa - xb) <= 1e-12 * scale;
            },
            .str => false,
        },
        .str => |sa| switch (b) {
            .str => |sb| std.mem.eql(u8, trimEnd(sa), trimEnd(sb)),
            .num => false,
        },
    };
}

fn valuesEqualMissingClass(a: Value, b: Value) bool {
    return switch (a) {
        .num => |xa| switch (b) {
            .num => |xb| {
                const am = std.math.isNan(xa);
                const bm = std.math.isNan(xb);
                if (am and bm) return true;
                if (am or bm) return false;
                if (xa == xb) return true;
                const scale = @max(@as(f64, 1.0), @max(@abs(xa), @abs(xb)));
                return @abs(xa - xb) <= 1e-12 * scale;
            },
            .str => false,
        },
        .str => |sa| switch (b) {
            .str => |sb| std.mem.eql(u8, trimEnd(sa), trimEnd(sb)),
            .num => false,
        },
    };
}

fn compareSortTables(
    allocator: std.mem.Allocator,
    ref: *const Dataset,
    got: *const ColumnTable,
    check_seq: bool,
) !usize {
    if (ref.rowCount() != got.row_count) {
        return @max(@as(usize, 1), @max(ref.rowCount(), got.row_count) - @min(ref.rowCount(), got.row_count));
    }
    var scan = try got.scanner(allocator, null);
    defer scan.deinit();
    var row: [3]Value = undefined;
    var diffs: usize = 0;
    for (0..ref.rowCount()) |i| {
        if (!try scan.nextRow(&row)) {
            diffs += 1;
            continue;
        }
        const rr = ref.row(i);
        if (!valuesEqualStrict(rr[0], row[0]) or !valuesEqualStrict(rr[1], row[1])) {
            diffs += 1;
        } else if (check_seq and !valuesEqualStrict(rr[2], row[2])) {
            diffs += 1;
        }
    }
    return diffs;
}

fn compareAggTables(
    allocator: std.mem.Allocator,
    ref: *const Dataset,
    got: *const ColumnTable,
    col_names: [6][]const u8,
) !struct { diffs: usize, rows: usize } {
    const idx_g = ref.indexOf(col_names[0]) orelse return .{ .diffs = 1, .rows = 0 };
    const idx_n = ref.indexOf(col_names[1]) orelse return .{ .diffs = 1, .rows = 0 };
    const idx_s = ref.indexOf(col_names[2]) orelse return .{ .diffs = 1, .rows = 0 };
    const idx_m = ref.indexOf(col_names[3]) orelse return .{ .diffs = 1, .rows = 0 };
    const idx_mn = ref.indexOf(col_names[4]) orelse return .{ .diffs = 1, .rows = 0 };
    const idx_mx = ref.indexOf(col_names[5]) orelse return .{ .diffs = 1, .rows = 0 };

    if (ref.rowCount() != got.row_count) {
        return .{
            .diffs = @max(@as(usize, 1), @max(ref.rowCount(), got.row_count) - @min(ref.rowCount(), got.row_count)),
            .rows = ref.rowCount(),
        };
    }

    // Sort reference rows by trimmed `grp` key (ascending ASCII).
    var ref_copy = try allocator.alloc([]const Value, ref.rowCount());
    defer allocator.free(ref_copy);
    for (0..ref.rowCount()) |i| ref_copy[i] = ref.row(i);
    const Ctx = struct {
        gidx: usize,
        fn less(ctx: @This(), a: []const Value, b: []const Value) bool {
            return ct_mod.cmpCharBytes(a[ctx.gidx].str, b[ctx.gidx].str, false) == .lt;
        }
    };
    std.sort.block([]const Value, ref_copy, Ctx{ .gidx = idx_g }, Ctx.less);

    var scan = try got.scanner(allocator, null);
    defer scan.deinit();
    var row: [6]Value = undefined;
    var diffs: usize = 0;
    for (ref_copy) |rr| {
        if (!try scan.nextRow(&row)) {
            diffs += 1;
            continue;
        }
        const ok =
            valuesEqualStrict(rr[idx_g], row[0]) and
            valuesEqualMissingClass(rr[idx_n], row[1]) and
            valuesEqualMissingClass(rr[idx_s], row[2]) and
            valuesEqualMissingClass(rr[idx_m], row[3]) and
            valuesEqualMissingClass(rr[idx_mn], row[4]) and
            valuesEqualMissingClass(rr[idx_mx], row[5]);
        if (!ok) diffs += 1;
    }
    return .{ .diffs = diffs, .rows = ref_copy.len };
}

pub fn runParitySuite(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    spill_dir: ?[]const u8,
    n_rows: usize,
    budget_bytes: usize,
    block_size: usize,
) !ParityReport {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var diags = diag.Diagnostics.init(a);
    var lib = Library.init(a);
    lib.diags = &diags;

    var pool = try BufferPool.init(allocator, io, spill_dir, budget_bytes, block_size);
    defer pool.deinit();

    const schema = [_]ColSpec{
        ColSpec.char("grp", 12),
        ColSpec.num("val"),
        ColSpec.num("seq"),
    };
    var ooc_tbl = try ColumnTable.init(allocator, &pool, &schema);
    defer ooc_tbl.deinit();

    const ref_src = try a.create(Dataset);
    ref_src.* = Dataset.init(a, "src");
    _ = try ref_src.addColumn("grp", .char);
    ref_src.setLen("grp", 12);
    _ = try ref_src.addColumn("val", .num);
    _ = try ref_src.addColumn("seq", .num);

    // Rich synthetic edge cases: mixed case, trailing blanks, special missings,
    // negative/zero/positive values, plus a dedicated all-missing group.
    const groups = [_][]const u8{
        "Alpha", "alpha", "BETA", "beta", "GAMMA", "a", "a  ", "GRP01", "GRP02", "GRP03",
        "GRP04", "GRP05", "GRP06", "GRP07", "GRP08", "GRP09", "GRP10", "GRP11", "GRP12",
    };
    const all_miss_group = "ONLY_MISS";
    const specials = [_]Value{
        Value.specialMissing('_'),
        Value.missing,
        Value.specialMissing('A'),
        Value.specialMissing('M'),
        Value.specialMissing('Z'),
    };

    var prng = std.Random.DefaultPrng.init(0x9494_2026);
    const rng = prng.random();
    var w = try ooc_tbl.writer();

    for (0..n_rows) |i| {
        const g: []const u8 = if (i % 97 == 0)
            all_miss_group
        else
            groups[rng.uintLessThan(usize, groups.len)];
        const v: Value = if (std.mem.eql(u8, g, all_miss_group))
            specials[rng.uintLessThan(usize, specials.len)]
        else if (rng.uintLessThan(u8, 10) < 2)
            specials[rng.uintLessThan(usize, specials.len)]
        else if (rng.uintLessThan(u8, 12) == 0)
            .{ .num = 0.0 }
        else
            .{ .num = @as(f64, @floatFromInt(rng.intRangeAtMost(i32, -50, 50))) / 2.0 };
        const seq = Value{ .num = @floatFromInt(i) };

        try ref_src.appendRow(&.{ .{ .str = g }, v, seq });
        try w.appendRow(&.{ .{ .str = g }, v, seq });
    }
    w.finish();
    try lib.put("src", ref_src);

    const pcx = proc.ProcCtx{ .arena = a, .lib = &lib, .diags = &diags };
    const run_budget = @max(block_size * 4, budget_bytes / 2);

    // 1. PROC SORT (ASCII, descending numeric, stability)
    const sort_asc_toks = try lexer.tokenize(a, "proc sort data=src out=s_asc; by grp descending val; run;", &diags);
    try proc.runSort(pcx, sort_asc_toks);
    if (diags.hasErrors()) return error.OpenSasRefError;
    const ref_asc = lib.find("s_asc") orelse return error.OpenSasRefError;
    const ooc_asc_res = try sort_mod.externalSort(allocator, &pool, &ooc_tbl, .{
        .keys = &.{ .{ .col = 0, .desc = false }, .{ .col = 1, .desc = true } },
        .linguistic = false,
        .nodupkey = false,
        .total_memory_budget = budget_bytes,
        .run_memory_budget = run_budget,
        .max_merge_fan_in = 8,
    });
    var ooc_asc = ooc_asc_res.table;
    defer ooc_asc.deinit();
    const diffs_asc = try compareSortTables(allocator, ref_asc, &ooc_asc, true);
    ooc_asc.discardBlocks();

    // 2. PROC SORT (SORTSEQ=LINGUISTIC, descending numeric, stability)
    const sort_ling_toks = try lexer.tokenize(a, "proc sort data=src out=s_ling sortseq=linguistic; by grp descending val; run;", &diags);
    try proc.runSort(pcx, sort_ling_toks);
    if (diags.hasErrors()) return error.OpenSasRefError;
    const ref_ling = lib.find("s_ling") orelse return error.OpenSasRefError;
    const ooc_ling_res = try sort_mod.externalSort(allocator, &pool, &ooc_tbl, .{
        .keys = &.{ .{ .col = 0, .desc = false }, .{ .col = 1, .desc = true } },
        .linguistic = true,
        .nodupkey = false,
        .total_memory_budget = budget_bytes,
        .run_memory_budget = run_budget,
        .max_merge_fan_in = 8,
    });
    var ooc_ling = ooc_ling_res.table;
    defer ooc_ling.deinit();
    const diffs_ling = try compareSortTables(allocator, ref_ling, &ooc_ling, true);
    ooc_ling.discardBlocks();

    // 3. PROC SORT NODUPKEY (blank-padded dedup + surviving row stability)
    const sort_nd_toks = try lexer.tokenize(a, "proc sort data=src out=s_nodup nodupkey; by grp; run;", &diags);
    try proc.runSort(pcx, sort_nd_toks);
    if (diags.hasErrors()) return error.OpenSasRefError;
    const ref_nd = lib.find("s_nodup") orelse return error.OpenSasRefError;
    const ooc_nd_res = try sort_mod.externalSort(allocator, &pool, &ooc_tbl, .{
        .keys = &.{.{ .col = 0, .desc = false }},
        .linguistic = false,
        .nodupkey = true,
        .total_memory_budget = budget_bytes,
        .run_memory_budget = run_budget,
        .max_merge_fan_in = 8,
    });
    var ooc_nd = ooc_nd_res.table;
    defer ooc_nd.deinit();
    const diffs_nd = try compareSortTables(allocator, ref_nd, &ooc_nd, true);
    ooc_nd.discardBlocks();

    // Shared out-of-core hash aggregation, sorted by `grp` for deterministic cell diff.
    const ooc_agg_res = try agg_mod.hashAggregate(allocator, &pool, &ooc_tbl, .{
        .group_cols = &.{0},
        .measure_cols = &.{1},
        .num_partitions = 8,
    });
    var ooc_agg_raw = ooc_agg_res.table;
    const ooc_agg_sorted_res = try sort_mod.externalSort(allocator, &pool, &ooc_agg_raw, .{
        .keys = &.{.{ .col = 0, .desc = false }},
        .linguistic = false,
        .nodupkey = false,
        .total_memory_budget = budget_bytes,
        .run_memory_budget = run_budget,
        .max_merge_fan_in = 8,
    });
    ooc_agg_raw.deinit();
    var ooc_agg = ooc_agg_sorted_res.table;
    defer ooc_agg.deinit();

    // 4. PROC SQL GROUP BY
    var sql_out: std.ArrayList(u8) = .empty;
    var titles: sql.Titles = .{};
    const sql_toks = try lexer.tokenize(
        a,
        "proc sql; create table agg_sql as select grp, count(val) as n, sum(val) as s, mean(val) as m, min(val) as mn, max(val) as mx from src group by grp order by grp; quit;",
        &diags,
    );
    try sql.run(a, &sql_out, &lib, &diags, &titles, sql_toks);
    if (diags.hasErrors()) return error.OpenSasRefError;
    const ref_sql = lib.find("agg_sql") orelse return error.OpenSasRefError;
    const cmp_sql = try compareAggTables(allocator, ref_sql, &ooc_agg, .{ "grp", "n", "s", "m", "mn", "mx" });

    // 5. PROC MEANS NWAY CLASS OUTPUT OUT=
    var means_out: std.ArrayList(u8) = .empty;
    const means_toks = try lexer.tokenize(
        a,
        "proc means data=src noprint nway; class grp; var val; output out=agg_means n=n sum=s mean=m min=mn max=mx; run;",
        &diags,
    );
    try proc.runMeans(pcx, &means_out, means_toks);
    if (diags.hasErrors()) return error.OpenSasRefError;
    const ref_means = lib.find("agg_means") orelse return error.OpenSasRefError;
    const cmp_means = try compareAggTables(allocator, ref_means, &ooc_agg, .{ "grp", "n", "s", "m", "mn", "mx" });

    return .{
        .checks = .{
            .{
                .name = "PROC SORT (ASCII, desc, stable)",
                .rows_compared = ref_asc.rowCount(),
                .diffs = diffs_asc,
                .runs_or_parts = ooc_asc_res.stats.runs_created,
                .note = "runs",
            },
            .{
                .name = "PROC SORT (SORTSEQ=LINGUISTIC)",
                .rows_compared = ref_ling.rowCount(),
                .diffs = diffs_ling,
                .runs_or_parts = ooc_ling_res.stats.runs_created,
                .note = "runs",
            },
            .{
                .name = "PROC SORT (NODUPKEY, stable)",
                .rows_compared = ref_nd.rowCount(),
                .diffs = diffs_nd,
                .runs_or_parts = ooc_nd_res.stats.runs_created,
                .note = "runs",
            },
            .{
                .name = "PROC SQL GROUP BY (N/SUM/MEAN/MIN/MAX)",
                .rows_compared = cmp_sql.rows,
                .diffs = cmp_sql.diffs,
                .runs_or_parts = ooc_agg_res.stats.partitions_used,
                .note = "parts",
            },
            .{
                .name = "PROC MEANS NWAY CLASS OUT=",
                .rows_compared = cmp_means.rows,
                .diffs = cmp_means.diffs,
                .runs_or_parts = ooc_agg_res.stats.partitions_used,
                .note = "parts",
            },
        },
    };
}
