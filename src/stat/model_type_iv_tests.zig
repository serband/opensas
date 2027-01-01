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
    // Ordered bridges in stream_type_iv_extended.sas.
    try check(10, .{ 2, 2, 1 }, .{ 85.795238095238, 74.7222222222223, 0.70588235294118 });
    try check(11, .{ 2, 2, 1 }, .{ 112.595238095238, 86.9458874458874, 0.43859649122806 });
    try check(12, .{ 3, 3, 5 }, .{ 449.517507002801, 676.053084616745, 6.3925087949752 });
    try check(13, .{ 3, 3, 3 }, .{ 372.751633986928, 235.624183006536, 2.63289141414144 });
}

fn check(id: usize, dfs: [3]usize, ss: [3]f64) !void {
    var budget = Budget{ .parent = t.allocator, .limit = 192 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        const ds = try sample(&.{ "a", "b", "y" });
        defer ds.deinit();
        const levels: usize = if (id >= 12) 4 else 3;
        for (1..levels + 1) |i| {
            for (1..levels + 1) |j| {
                const omit = switch (id) {
                    1 => false,
                    2, 8 => i == 1 and j == 1,
                    3, 6 => i == j,
                    4 => (i == 3) != (j == 3),
                    5 => (i == 1 and j == 1) or (i == 2 and j == 3),
                    7 => j < i or j > i + 1,
                    9 => i != j,
                    10 => (i == 1 and j == 3) or (i == 3 and j != 3),
                    11 => (i == 1 and j != 1) or (i == 3 and j == 1),
                    12 => (i == 1 and j > 2) or (i == 4 and j < 3),
                    13 => (i == 1 and j > 2) or (i == 2 and j == 4) or (i == 3 and j == 1) or (i == 4 and j < 3),
                    else => unreachable,
                };
                if (omit) continue;
                if (id >= 10) {
                    for (1..3 + (i + j + 1) % 3) |r| {
                        const y = 3 * i + 2 * j + 1 + i * j + (7 * i + 11 * j + 3 + r) % 5;
                        try ds.appendRow(&.{ num(i), num(j), num(y) });
                    }
                    continue;
                }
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
            for (ss, dfs, 0..) |expected, df, k| {
                errdefer std.debug.print("table {d}, reference {?d}, effect {d}\n", .{ id, ref, k });
                const result = try stream.effects.testEffect(&rows, &fit, .type_iv, k);
                try t.expectEqual(df, result.df);
                try t.expectApproxEqAbs(expected, result.ss.?, 1e-8);
                try t.expectEqual(k != 2 and (id == 2 or id == 3 or id == 5 or id == 6 or id == 8 or id >= 10), result.non_unique);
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

// Masks remove cells in CLASS order, last factor changing fastest.
// Cases 21–26 plus eight additional SAS 9.4 M9 tables.
test "Type IV SAS three-way crossed tables including absent common slices" {
    try checkThree(1, .{ 2, 2, 1, 4, 2, 2, 3 }, .{ 1153.73506151142, 846.836408904512, 354.710784313724, 44.9622305687429, 23.6820252277501, 38.5628941836016, 7.67053364269116 });
    try checkThree(12358, .{ 2, 2, 1, 2, 2, 1, 1 }, .{ 985.246110325318, 344.363636363636, 318.935185185185, 27.8393421884881, 22.2808349146108, 7.78703703703701, 6.75 });
    try checkThree(86058, .{ 2, 2, 1, 4, 0, 2, 0 }, .{ 260.837420526792, 577.182332220985, 145.413461538461, 32.0515695067259, 0, 12.5108370702542, 0 });
    try checkThree(197379, .{ 2, 2, 1, 1, 2, 2, 1 }, .{ 431.546874999999, 292.453737745098, 176.641025641026, 0.16025641025641, 3.84834558823532, 10.9439338235293, 0 });
    try checkThree(65538, .{ 2, 2, 1, 4, 2, 2, 2 }, .{ 832.385708401976, 586.20998077979, 236.415300546447, 43.7851282051281, 7.44393939393945, 9.11649831649828, 1.09469696969692 });
    try checkThree(61488, .{ 2, 2, 1, 1, 2, 2, 1 }, .{ 306.177877428999, 270.690209267563, 239.401666666665, 2.74999999999995, 17.3737745098037, 12.510837070254, 0.20454545454543 });
    try checkThree(74916, .{ 2, 2, 1, 2, 1, 0, 0 }, .{ 420.355601948502, 168.593137254901, 69.9310344827591, 21.0992647058823, 1.42105263157892, 0, 0 });
    try checkThree(8865, .{ 2, 2, 1, 3, 2, 1, 0 }, .{ 689.602239884392, 267.789045553145, 238.588235294117, 7.69549671434085, 10.1960784313726, 15.3725490196079, 0 });
    try checkThree(4613, .{ 2, 2, 1, 4, 2, 2, 0 }, .{ 1078.63776200135, 687.573188405797, 271.077519379844, 40.4121501569923, 22.3471599402089, 24.4362745098036, 0 });
    try checkThree(9348, .{ 2, 2, 1, 4, 2, 2, 0 }, .{ 1012.58586122733, 342.434210526316, 207.824074074074, 45.8928850238745, 23.4262609649123, 26.7804437564504, 0 });
    try checkThree(10266, .{ 2, 2, 1, 3, 1, 2, 0 }, .{ 600.862279755483, 257.929824561403, 250.568181818182, 5.17485455720747, 1.42105263157896, 24.1277573529411, 0 });
    try checkThree(1408, .{ 2, 2, 1, 3, 1, 2, 2 }, .{ 1219.73983739837, 591.347611422472, 175.578525641026, 60.1865452198235, 26.6682692307693, 41.6006674082313, 3.83129403040404 });
    try checkThree(12037, .{ 2, 2, 1, 1, 1, 1, 0 }, .{ 1008.48602484471, 292.744639376217, 209.454545454545, 22.6875, 22.0052083333333, 15.3725490196077, 0 });
    try checkThree(34329, .{ 2, 2, 1, 3, 1, 1, 0 }, .{ 647.940374585111, 812.84872611465, 155.25, 35.1624626307927, 0.00520833333333, 33.3333333333338, 0 });
}

fn checkThree(mask: u18, dfs: [7]usize, ss: [7]f64) !void {
    var budget = Budget{ .parent = t.allocator, .limit = 512 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        const ds = try sample(&.{ "a", "b", "c", "y" });
        defer ds.deinit();
        for (1..4) |i| {
            for (1..4) |j| {
                for (1..3) |k| {
                    const cell = ((i - 1) * 3 + (j - 1)) * 2 + (k - 1);
                    if (((mask >> @as(u5, @intCast(cell))) & 1) != 0) continue;
                    for (1..3 + (i + j + k) % 3) |r| {
                        const y = 3 * i + 2 * j + k + i * j * k +
                            (7 * i + 11 * j + 3 * k + r) % 5;
                        try ds.appendRow(&.{ num(i), num(j), num(k), num(y) });
                    }
                }
            }
        }
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 2 });
        defer input.deinit();
        const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
        defer a.deinit();
        const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
        defer b.deinit();
        const c = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 2 });
        defer c.deinit();
        for ([_]?usize{ null, 0, 1, 2 }) |ref| {
            const classes = [_]design.Effect{
                .{ .store = a, .reference = ref },
                .{ .store = b, .reference = ref },
                .{ .store = c, .reference = if (ref) |rank| rank % 2 else null },
            };
            const interactions = [_]design.Interaction{
                .{ .classes = &.{ classes[1], classes[0] } },
                .{ .classes = &.{ classes[2], classes[0] } },
                .{ .classes = classes[1..] },
                .{ .classes = &.{ classes[2], classes[0], classes[1] } },
            };
            const plan = design.Plan{ .response = 3, .classes = &classes, .interactions = &interactions };
            var rows = try design.Reader.open(&budget, &input, plan);
            defer rows.deinit();
            var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
            defer fit.deinit();
            try t.expectError(error.InvalidEffect, stream.effects.testEffect(&rows, &fit, .type_iv, 7));
            for (ss, dfs, 0..) |expected, df, term| {
                errdefer std.debug.print("mask {x}, reference {?d}, term {d}\n", .{ mask, ref, term });
                const result = try stream.effects.testEffect(&rows, &fit, .type_iv, term);
                try t.expectEqual(df, result.df);
                try t.expectApproxEqAbs(expected, result.ss.?, 1e-8);
                if (df == 0) try t.expect(result.statistic == null and result.p_value == null);
            }
            if (ref == 0 and mask == 65538) {
                var model = try stream.FittedModel.train(&budget, &input, plan, .least_squares);
                defer model.deinit();
                try model.save(t.io, tmp.dir, "three", .{});
            }
        }
    }
    if (mask != 65538) return;
    var stored = try stream.FittedModel.restore(&budget, t.io, tmp.dir, "three");
    defer stored.deinit();
    const used = budget.used;
    const limit = budget.limit;
    budget.limit = used + 3000;
    try t.expectError(error.OutOfMemory, stream.effects.storedTypeIV(&stored, 3));
    try t.expectEqual(used, budget.used);
    budget.limit = limit;
    for (ss, dfs, 0..) |expected, df, term| {
        const result = try stream.effects.storedTypeIV(&stored, term);
        try t.expectEqual(df, result.df);
        try t.expectApproxEqAbs(expected, result.ss.?, 1e-8);
    }
}

fn extendedSample(id: usize) !*Dataset {
    const ds = try sample(&.{ "a", "b", "c", "x", "z", "y" });
    errdefer ds.deinit();
    const na: usize = if (id == 44) 4 else 3;
    const nc: usize = if (id == 34) 3 else 2;
    for (1..na + 1) |a| {
        for (1..4) |b| {
            if ((id == 31 or id == 32 or id == 34) and b > a) continue;
            if (id == 33 and a * b == 3) continue;
            for (1..nc + 1) |c| {
                if (id == 34 and c > b) continue;
                for (1..3 + (a + b + c) % 3) |r| {
                    const x = @as(f64, @floatFromInt(r)) - 2;
                    const y = 3 * a + 2 * b + c + a * b * c + (7 * a + 11 * b + 3 * c + r) % 5;
                    try ds.appendRow(&.{ num(a), num(b), num(c), .{ .num = x }, .{ .num = x * x }, num(y) });
                }
            }
        }
    }
    return ds;
}

fn checkEffects(id: usize, rows: *design.Reader, kind: stream.effects.Kind, dfs: []const usize, ss: []const f64) !void {
    var fit = try design.leastSquaresWithOptions(rows, .{ .covariance = true });
    defer fit.deinit();
    for (ss, dfs, 0..) |expected, df, index| {
        errdefer std.debug.print("table {d}, {s}, effect {d}\n", .{ id, @tagName(kind), index });
        const value = try stream.effects.testEffect(rows, &fit, kind, index);
        try t.expectEqual(df, value.df);
        try t.expectApproxEqAbs(expected, value.ss.?, 1e-8);
    }
}

test "Type IV SAS unequal nesting, partial crosses and ordered main effects" {
    var budget = Budget{ .parent = t.allocator, .limit = 256 * 1024 };
    defer std.debug.assert(budget.used == 0);
    for (31..35) |id| {
        const ds = try extendedSample(id);
        defer ds.deinit();
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4, 5 }, .max_batch = 2 });
        defer input.deinit();
        const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
        defer a.deinit();
        const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
        defer b.deinit();
        const c = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 2 });
        defer c.deinit();
        const x = design.Effect{ .store = a };
        const y = design.Effect{ .store = b };
        const z = design.Effect{ .store = c };
        const ab = design.Interaction{ .classes = &.{ x, y } };
        const ac = design.Interaction{ .classes = &.{ x, z } };
        const abc = design.Interaction{ .classes = &.{ x, y, z } };
        const plan: design.Plan = switch (id) {
            31 => .{ .response = 5, .classes = &.{x}, .interactions = &.{ab} },
            32 => .{ .response = 5, .classes = &.{ x, z }, .interactions = &.{ ab, ac, abc } },
            33 => .{ .response = 5, .classes = &.{ x, y }, .interactions = &.{ab} },
            34 => .{ .response = 5, .classes = &.{x}, .interactions = &.{ ab, abc } },
            else => unreachable,
        };
        var rows = try design.Reader.open(&budget, &input, plan);
        defer rows.deinit();
        // Engine order places the two main effects before B(A) in case 32.
        switch (id) {
            31 => {
                try checkEffects(id, &rows, .type_ii, &.{ 2, 3 }, &.{ 1369.51196581196, 733.435653235653 });
                for ([_]stream.effects.Kind{ .type_iii, .type_iv }) |kind|
                    try checkEffects(id, &rows, kind, &.{ 2, 3 }, &.{ 1259.91170058132, 733.435653235653 });
            },
            32 => {
                const df = &[_]usize{ 2, 1, 3, 2, 3 };
                try checkEffects(id, &rows, .type_ii, df, &.{ 1410.27390180878, 235.953459320948, 612.270718778916, 36.7902753309845, 44.725312967115 });
                try checkEffects(id, &rows, .type_iii, df, &.{ 1120.96834714548, 149.289803921568, 619.024079783259, 32.382711786372, 44.7253129671151 });
                try checkEffects(id, &rows, .type_iv, df, &.{ 1120.96834714548, 211.168269230768, 619.024079783259, 32.382711786372, 44.7253129671151 });
            },
            33 => {
                const df = &[_]usize{ 2, 2, 2 };
                try checkEffects(id, &rows, .type_ii, df, &.{ 666.744274695493, 505.827608028827, 3.157312606093 });
                try checkEffects(id, &rows, .type_iii, df, &.{ 661.558045362783, 501.574121244507, 3.157312606093 });
                try checkEffects(id, &rows, .type_iv, df, &.{ 518.483572384777, 389.709332568368, 3.157312606093 });
            },
            34 => {
                const df = &[_]usize{ 2, 3, 4 };
                try checkEffects(id, &rows, .type_ii, df, &.{ 1370.40996168582, 1125.2, 577.522222222221 });
                try checkEffects(id, &rows, .type_iii, df, &.{ 1073.52968833741, 1267.68019184652, 577.522222222222 });
                try checkEffects(id, &rows, .type_iv, df, &.{ 1347.80461538461, 1267.68019184652, 577.522222222222 });
            },
            else => unreachable,
        }
    }
}

test "Type IV SAS CLASS slopes, repeated powers, separate squares and reversed terms" {
    var budget = Budget{ .parent = t.allocator, .limit = 192 * 1024 };
    defer std.debug.assert(budget.used == 0);
    for (41..48) |id| {
        const ds = try extendedSample(id);
        defer ds.deinit();
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4, 5 }, .max_batch = 2 });
        defer input.deinit();
        const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
        defer a.deinit();
        for ([_]?usize{ null, 0, 1, a.count - 1 }) |ref| {
            const classes = [_]design.Effect{.{ .store = a, .reference = ref }};
            const linear = design.Interaction{ .numeric = &.{3}, .classes = &classes };
            const square = design.Interaction{ .numeric = &.{ 3, 3 } };
            const curve = design.Interaction{ .numeric = &.{ 3, 3 }, .classes = &classes };
            const interactions: []const design.Interaction = switch (id) {
                41 => &.{linear},
                42 => &.{ linear, .{ .numeric = &.{4}, .classes = &classes } },
                43, 44 => &.{ square, linear, curve },
                45 => &.{ square, linear },
                46 => &.{ square, curve },
                47 => &.{ square, curve, linear },
                else => unreachable,
            };
            var rows = try design.Reader.open(&budget, &input, .{ .response = 5, .numeric = if (id == 42) &.{ 3, 4 } else &.{3}, .classes = &classes, .interactions = interactions });
            defer rows.deinit();
            // X is first in design order. An independent column Z=X*X
            // must not acquire the repeated-X coefficient in SAS E4.
            for ([_]stream.effects.Kind{ .type_iii, .type_iv }) |kind| {
                const slope: f64 = if (kind == .type_iv and (id == 43 or id == 47)) 0.40805798053757 else 0.0503144654088;
                switch (id) {
                    41 => try checkEffects(id, &rows, kind, &.{ 1, 2, 2 }, &.{ 1.63333333333333, 1402.19768518518, 46.5680555555555 }),
                    42 => try checkEffects(id, &rows, kind, &.{ 1, 1, 2, 2, 2 }, &.{ slope, 1.97253668763103, 731.786043725665, 17.4376310272536, 8.89735324947591 }),
                    43 => try checkEffects(id, &rows, kind, &.{ 1, 2, 1, 2, 2 }, &.{ slope, 731.786043725665, 1.97253668763103, 17.4376310272536, 8.89735324947591 }),
                    44 => try checkEffects(id, &rows, kind, &.{ 1, 3, 1, 3, 3 }, &.{ if (kind == .type_iv) 0.80246511964146 else 0.02889150943396, 1693.93710691823, 5.33774567610065, 17.4614124737945, 10.319919418239 }),
                    45 => try checkEffects(id, &rows, kind, &.{ 1, 2, 1, 2 }, &.{ slope, 1402.19768518518, 1.97253668763103, 46.5680555555555 }),
                    46 => try checkEffects(id, &rows, kind, &.{ 1, 2, 1, 2 }, &.{ slope, 781.837301587301, 1.97253668763103, 38.0277777777778 }),
                    47 => try checkEffects(id, &rows, kind, &.{ 1, 2, 1, 2, 2 }, &.{ slope, 731.786043725665, 1.97253668763103, 8.89735324947591, 17.4376310272536 }),
                    else => unreachable,
                }
            }
        }
    }
}
