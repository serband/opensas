//! SAS 9.4 base.summary is wide: one observation per level, even when
//! several analysis variables share a vertical block in the listing.
const std = @import("std");
const proc = @import("../proc.zig");
const Dataset = @import("../dataset.zig").Dataset;
const Column = @import("../dataset.zig").Column;
const Value = @import("../value.zig").Value;
const diag = @import("../diag.zig");

pub const quantiles = @import("summary_quantiles.zig");

pub const Options = struct {
    by: []const usize = &.{},
    class: []const usize = &.{},
    variables: []const usize,
    stats: []const proc.StatKind,
    heads: []const []const u8 = &.{},
    nobs: bool = true,
    count_width: usize,
    maxdec: ?u8 = null,
    alpha: f64 = 0.05,
};

/// The schema and one reusable observation. Only the name and label
/// columns are constant. A consumer must copy or pack the row before reuse.
pub const Table = struct {
    ds: Dataset,
    cells: []Value,
    starts: []usize,
    nobs: ?usize = null,

    /// A listing has no generated SAS names to validate. Use positional
    /// numeric slots and omit the capture-only VName and Label columns.
    pub fn initListing(a: std.mem.Allocator, src: *const Dataset, o: Options) !Table {
        var ds = Dataset.init(a, "Summary");
        for (o.by) |ci| try ds.columns.append(a, src.columns.items[ci]);
        for (o.class) |ci| try ds.columns.append(a, src.columns.items[ci]);
        const nobs = if (o.nobs and o.class.len > 0) ds.columns.items.len else null;
        const starts = try a.alloc(usize, o.variables.len);
        const first = ds.columns.items.len + @as(usize, @intFromBool(nobs != null));
        for (starts, 0..) |*start, i| start.* = first + i * o.stats.len;
        try ds.columns.appendNTimes(a, .{ .name = "", .type = .num, .len = 8 }, @intFromBool(nobs != null) + starts.len * o.stats.len);
        return .{ .ds = ds, .cells = try a.alloc(Value, ds.columns.items.len), .starts = starts, .nobs = nobs };
    }

    pub fn init(a: std.mem.Allocator, d: *diag.Diagnostics, src: *const Dataset, o: Options) diag.Error!Table {
        var ds = Dataset.init(a, "Summary");
        for (o.by) |ci| try add(&ds, d, src.columns.items[ci]);
        for (o.class) |ci| {
            var col = src.columns.items[ci];
            if (col.type == .num and col.format == null) col.format = "BEST12.";
            try add(&ds, d, col);
        }
        const count = try std.fmt.allocPrint(a, "BEST{d}.", .{o.count_width});
        const decimal = if (o.maxdec) |dec| try std.fmt.allocPrint(a, "12.{d}", .{dec}) else "BEST12.";
        const nobs = if (o.nobs and o.class.len > 0) ds.columns.items.len else null;
        if (nobs != null) try add(&ds, d, .{ .name = "NObs", .type = .num, .len = 8, .label = "N Obs", .format = count });
        const multi = o.variables.len > 1;
        var labels = false;
        for (o.variables) |ci| labels = labels or proc.meansLabel(src.columns.items[ci]) != null;
        const starts = try a.alloc(usize, o.variables.len);
        for (o.variables, starts) |ci, *start| {
            const col = src.columns.items[ci];
            if (multi) {
                try add(&ds, d, .{ .name = try prefix(a, "VName_", col.name), .type = .char, .len = col.name.len, .label = "Variable" });
                if (labels) try add(&ds, d, .{ .name = try prefix(a, "Label_", col.name), .type = .char, .len = @max(1, if (proc.meansLabel(col)) |label| label.len else 0), .label = "Label" });
            }
            start.* = ds.columns.items.len;
            for (o.stats, 0..) |stat, j| {
                const head = if (j < o.heads.len) o.heads[j] else "";
                const suffix = if (head.len == 0) proc.statSasName(stat) else switch (stat) {
                    .q1 => "P25",
                    .median => "P50",
                    .q3 => "P75",
                    else => proc.statSasName(stat),
                };
                // M9 reserves two bytes of the SAS name for disambiguation.
                const stem = col.name[0..@min(col.name.len, 29 - suffix.len)];
                const name = try std.fmt.allocPrint(a, "{s}_{s}", .{ stem, suffix });
                const fmt = switch (stat) {
                    .n, .nmiss => count,
                    .t => "7.2",
                    .probt => "PVALUE6.4",
                    else => decimal,
                };
                const label = if (head.len != 0) head else try proc.meansHeader(a, stat, o.alpha);
                try add(&ds, d, .{ .name = name, .type = .num, .len = 8, .format = fmt, .label = label });
            }
        }
        const cells = try a.alloc(Value, ds.columns.items.len);
        for (ds.columns.items, cells) |c, *v| v.* = if (c.type == .char) .{ .str = "" } else Value.missing;
        if (multi) for (o.variables, starts) |ci, start| {
            const col = src.columns.items[ci];
            cells[start - @as(usize, if (labels) 2 else 1)] = .{ .str = col.name };
            if (labels) cells[start - 1] = .{ .str = proc.meansLabel(col) orelse "" };
        };
        return .{ .ds = ds, .cells = cells, .starts = starts, .nobs = nobs };
    }

    fn prefix(a: std.mem.Allocator, p: []const u8, name: []const u8) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}{s}", .{ p, name[0..@min(name.len, 30 - p.len)] });
    }

    fn add(ds: *Dataset, d: *diag.Diagnostics, c: Column) diag.Error!void {
        if (ds.indexOf(c.name) != null)
            return d.fail(error.ParseError, 0, "ODS OUTPUT: ambiguous generated column {s}", .{c.name});
        try ds.columns.append(ds.arena, c);
    }

    pub fn frequency(t: *Table, n: usize) void {
        if (t.nobs) |i| t.cells[i] = .{ .num = @floatFromInt(n) };
    }

    pub fn set(t: *Table, v: usize, j: usize, x: f64) void {
        t.cells[t.starts[v] + j] = if (std.math.isFinite(x)) .{ .num = x } else Value.missing;
    }
};

test "M9 Summary column order, lengths, labels and formats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = diag.Diagnostics.init(a);
    var ds = Dataset.init(a, "source");
    _ = try ds.addColumnLike("grp", .{ .name = "grp", .type = .char, .label = "Category", .len = 3 });
    _ = try ds.addColumnLike("Amt", .{ .name = "Amt", .type = .num, .label = "Amount" });
    _ = try ds.addColumn("y", .num);
    const result = try Table.init(a, &d, &ds, .{
        .class = &.{0},
        .variables = &.{ 1, 2 },
        .stats = &.{ .sum, .std, .nmiss },
        .count_width = 1,
    });
    const c = result.ds.columns.items;
    const names = [_][]const u8{ "grp", "NObs", "VName_Amt", "Label_Amt", "Amt_Sum", "Amt_StdDev", "Amt_NMiss", "VName_y", "Label_y", "y_Sum", "y_StdDev", "y_NMiss" };
    try std.testing.expectEqual(names.len, c.len);
    for (c, names) |col, name| try std.testing.expectEqualStrings(name, col.name);
    try std.testing.expectEqualStrings("Category", c[0].label.?);
    try std.testing.expectEqualStrings("N Obs", c[1].label.?);
    try std.testing.expectEqualStrings("BEST1.", c[1].format.?);
    try std.testing.expectEqualStrings("Variable", c[2].label.?);
    try std.testing.expectEqual(@as(usize, 3), c[2].len.?);
    try std.testing.expectEqual(@as(usize, 6), c[3].len.?);
    try std.testing.expectEqualStrings("BEST12.", c[5].format.?);
    try std.testing.expectEqualStrings("N Miss", c[6].label.?);
    try std.testing.expectEqual(@as(usize, 1), c[8].len.?);
    try std.testing.expectEqualStrings("", result.cells[8].str);
    _ = try ds.addColumn("ABCDEFGHIJKLMNOPQRSTUVWXYZ123456", .num);
    const long = try Table.init(a, &d, &ds, .{ .variables = &.{3}, .stats = &.{ .n, .mean, .std }, .count_width = 2 });
    try std.testing.expectEqualStrings("ABCDEFGHIJKLMNOPQRSTUVWXYZ12_N", long.ds.columns.items[0].name);
    try std.testing.expectEqualStrings("ABCDEFGHIJKLMNOPQRSTUVWXY_Mean", long.ds.columns.items[1].name);
    try std.testing.expectEqualStrings("ABCDEFGHIJKLMNOPQRSTUVW_StdDev", long.ds.columns.items[2].name);
}
