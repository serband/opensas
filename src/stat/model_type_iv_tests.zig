const std = @import("std");
const t = std.testing;
const stream = @import("stream.zig");
const design = stream.design;
const Budget = @import("../engine/budget.zig").Budget;
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;

fn num(x: usize) Value {
    return .{ .num = @floatFromInt(x) };
}

fn sample(names: []const []const u8) !*Dataset {
    const ds = try Dataset.createOwned(t.allocator, "input");
    errdefer ds.deinit();
    for (names) |name| _ = try ds.addColumn(name, .num);
    return ds;
}

// SAS 9.4 M9 GLM SS4 and E4, tests/fixtures/stat/stream_type_iv.sas.
// Cases 6 and 8 reverse CLASS ordering. Changing reference coding alone
// must leave all hypotheses invariant.
test "Type IV SAS complete, asymmetric, disconnected and acyclic tables" {
    try check(1, .{ 2, 2, 4 }, .{ 480.26923076923, 337.423076923076, 16.3689458689458 });
    try check(2, .{ 2, 2, 3 }, .{ 360.412280701754, 293.382089552239, 16.0193274062621 });
    try check(3, .{ 2, 2, 1 }, .{ 169.821428571428, 132.107142857142, 1.28571428571424 });
    try check(4, .{ 1, 1, 1 }, .{ 69.6315789473685, 45.6315789473683, 0.1578947368421 });
    try check(5, .{ 2, 2, 2 }, .{ 363.881868131867, 177.057692307691, 14.7829670329669 });
    try check(6, .{ 2, 2, 1 }, .{ 205.821428571428, 140.785714285714, 1.28571428571426 });
    try check(7, .{ 2, 2, 0 }, .{ 103.416666666666, 51.0833333333333, 0 });
    try check(8, .{ 2, 2, 3 }, .{ 360.958520179371, 285.713004484304, 16.0193274062621 });
    try check(9, .{ 0, 0, 0 }, .{ 0, 0, 0 });
    // A two-by-two cycle with a bridge to the last level lacks a
    // direct common slice. Require an explicit unsupported result.
    try check(10, .{ 0, 0, 0 }, .{ 0, 0, 0 });
}

fn check(id: usize, dfs: [3]usize, ss: [3]f64) !void {
    var budget = Budget{ .parent = t.allocator, .limit = 192 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        const ds = try sample(&.{ "a", "b", "y" });
        defer ds.deinit();
        for (1..4) |i| {
            for (1..4) |j| {
                const omit = switch (id) {
                    1 => false,
                    2, 8 => i == 1 and j == 1,
                    3, 6 => i == j,
                    4 => (i == 3) != (j == 3),
                    5 => (i == 1 and j == 1) or (i == 2 and j == 3),
                    7 => j < i or j > i + 1,
                    9 => i != j,
                    10 => (i == 1 and j == 3) or (i == 3 and j != 3),
                    else => unreachable,
                };
                if (omit) continue;
                const reverse = id == 6 or id == 8;
                for (1..3 + (i + 2 * j) % 3) |r| {
                    const y = 3 * i + 2 * j + i * j + (i + 3 * j + r) % 5;
                    try ds.appendRow(&.{ num(if (reverse) 4 - i else i), num(if (reverse) 4 - j else j), num(y) });
                }
            }
        }
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 }, .max_batch = 2 });
        defer input.deinit();
        const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
        defer a.deinit();
        const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
        defer b.deinit();
        for ([_]?usize{ null, 0, 1, 2 }) |ref| {
            const classes = [_]design.Effect{ .{ .store = a, .reference = ref }, .{ .store = b, .reference = ref } };
            const plan = design.Plan{ .response = 2, .classes = &classes, .interactions = &.{.{ .classes = &.{ classes[1], classes[0] } }} };
            var rows = try design.Reader.open(&budget, &input, plan);
            defer rows.deinit();
            var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
            defer fit.deinit();
            try t.expectError(error.InvalidEffect, stream.effects.testEffect(&rows, &fit, .type_iv, 3));
            if (id == 10) {
                try t.expectError(error.UnsupportedTypeIV, stream.effects.testEffect(&rows, &fit, .type_iv, 0));
                continue;
            }
            for (ss, dfs, 0..) |expected, df, k| {
                errdefer std.debug.print("table {d}, reference {?d}, effect {d}\n", .{ id, ref, k });
                const result = try stream.effects.testEffect(&rows, &fit, .type_iv, k);
                try t.expectEqual(df, result.df);
                try t.expectApproxEqAbs(expected, result.ss.?, 1e-8);
                try t.expectEqual(k != 2 and (id == 2 or id == 3 or id == 5 or id == 6 or id == 8), result.non_unique);
                if (df == 0) try t.expect(result.statistic == null and result.p_value == null);
            }
            if (id == 3 or id == 6) {
                const result = try stream.effects.testEffect(&rows, &fit, .type_iii, 0);
                try t.expectApproxEqAbs(@as(f64, 235.5), result.ss.?, 1e-8);
            }
            if (ref == 0 and id == 3) {
                var model = try stream.FittedModel.train(&budget, &input, plan, .least_squares);
                defer model.deinit();
                try model.save(t.io, tmp.dir, "typeiv", .{});
            }
        }
    }
    if (id != 3) return;
    var stored = try stream.FittedModel.restore(&budget, t.io, tmp.dir, "typeiv");
    defer stored.deinit();
    for (ss, dfs, 0..) |expected, df, k| {
        const result = try stream.effects.storedTypeIV(&stored, k);
        try t.expectEqual(df, result.df);
        try t.expectApproxEqAbs(expected, result.ss.?, 1e-8);
    }
    const used = budget.used;
    budget.limit = used + 1;
    try t.expectError(error.OutOfMemory, stream.effects.storedTypeIV(&stored, 0));
    try t.expectEqual(used, budget.used);
}
