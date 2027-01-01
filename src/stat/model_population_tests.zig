const std = @import("std");
const t = std.testing;
const stream = @import("stream.zig");
const design = stream.design;
const Budget = @import("../engine/budget.zig").Budget;
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;
const Margins = stream.margins.Margins;
const Level = stream.margins.Level;

fn num(x: usize) Value {
    return .{ .num = @floatFromInt(x) };
}

fn eq(x: f64, y: f64) !void {
    try t.expectApproxEqAbs(x, y, 1e-8);
}

const Layout = enum { complete, missing_y, gap, singleton };

fn data(layout: Layout) !*Dataset {
    const ds = try Dataset.createOwned(t.allocator, "input");
    errdefer ds.deinit();
    for ([_][]const u8{ "a", "b", "x", "y" }) |name| _ = try ds.addColumn(name, .num);
    for (1..3) |a| for (1..4) |b| {
        if (a == 1 and ((layout == .gap and b == 2) or (layout == .singleton and b != 1))) continue;
        for (1..a + b + 2) |j| {
            const x = 2 * a + 3 * b + j;
            const y = 4 * a + 2 * b + a * b + (3 * j + 2 * a + b) % 7;
            try ds.appendRow(&.{ num(a), num(b), num(x), .{ .num = num(y).num + 0.25 * num(x).num } });
        }
    };
    if (layout == .missing_y) {
        for ([_]usize{ 24, 33 }) |x| try ds.appendRow(&.{ num(1), num(3), num(x), Value.missing });
        try ds.appendRow(&.{ num(2), num(1), Value.missing, num(123) });
    }
    return ds;
}

// SAS OnDemand 9.4 M9, stream_population.sas. Also check L directly.
test "engine models population defaults, AT, observed and BYLEVEL with unused responses" {
    const Case = struct { options: stream.margins.Options, mean: [2]f64, se: [2]f64 };
    const at = &[_]stream.margins.Setting{.{ .column = 2, .value = 9 }};
    const cases = [_]Case{
        .{ .options = .{}, .mean = .{ 16.0973796963139, 21.871428733909 }, .se = .{ 0.94665610618579, 0.63565225531662 } },
        .{ .options = .{ .at = &.{} }, .mean = .{ 15.8246193570608, 21.5986683946559 }, .se = .{ 1.4166091924218, 0.80201147433372 } },
        .{ .options = .{ .at = at }, .mean = .{ 15.3532094071091, 21.1272584447042 }, .se = .{ 0.85270850959896, 1.50662891191386 } },
        .{ .options = .{ .weighting = .observed }, .mean = .{ 16.8969448014036, 22.6709938389987 }, .se = .{ 0.78506703350121, 0.75174154340189 } },
        .{ .options = .{ .weighting = .bylevel }, .mean = .{ 19.4816578452196, 22.6333333333333 }, .se = .{ 1.72131874638065, 0.59891959796818 } },
        .{ .options = .{ .weighting = .observed, .population = .estimation }, .mean = .{ 16.6718246087434, 22.4458736463385 }, .se = .{ 0.82294405011009, 0.71075492197907 } },
        .{ .options = .{ .weighting = .bylevel, .population = .estimation }, .mean = .{ 16.4375, 22.6333333333333 }, .se = .{ 0.66961246705686, 0.59891959796818 } },
        .{ .options = .{ .weighting = .observed, .at = at }, .mean = .{ 16.1527745121989, 21.926823549794 }, .se = .{ 1.02348937629131, 1.7410452245502 } },
        .{ .options = .{ .weighting = .bylevel, .at = at }, .mean = .{ 19.4816578452196, 22.6333333333333 }, .se = .{ 1.72131874638065, 0.59891959796818 } },
    };
    const ds = try data(.missing_y);
    defer ds.deinit();
    for ([_]usize{ 96 * 1024, 8 * 1024 * 1024 }) |limit| {
        var budget = Budget{ .parent = t.allocator, .limit = limit };
        defer std.debug.assert(budget.used == 0);
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 2 });
        defer input.deinit();
        const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
        defer a.deinit();
        const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
        defer b.deinit();
        const classes = [_]design.Effect{ .{ .store = a, .reference = 1 }, .{ .store = b, .reference = 2 } };
        const interactions = [_]design.Interaction{ .{ .numeric = &.{ 2, 2 } }, .{ .classes = &classes } };
        const first = &[_]Level{.{ .column = 0, .rank = 0 }};
        const second = &[_]Level{.{ .column = 0, .rank = 1 }};
        for (1..3) |n| {
            var rows = try design.Reader.open(&budget, &input, .{ .response = 3, .numeric = &.{2}, .classes = &classes, .interactions = interactions[0..n] });
            defer rows.deinit();
            var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
            defer fit.deinit();
            try t.expectEqual(27, fit.rows);
            if (n == 2) {
                var by = try Margins.initWithOptions(&rows, &fit, .{ .weighting = .bylevel }, 0.05);
                defer by.deinit();
                const pred = try by.mean(first);
                try eq(16.812640151221, pred.mean);
                try eq(2.13869863870026, pred.se_eta);
                try eq(22.6333333333333, (try by.mean(second)).mean);
                continue;
            }
            for (cases, 0..) |case, i| {
                var table = try Margins.initWithOptions(&rows, &fit, case.options, 0.05);
                defer table.deinit();
                for ([_][]const Level{ first, second }, case.mean, case.se) |levels, m, se| {
                    const pred = try table.mean(levels);
                    try eq(m, pred.mean);
                    try eq(se, pred.se_eta);
                }
                try eq(case.mean[0] - case.mean[1], (try table.difference(first, second)).estimate);
                var l: [6]f64 = undefined;
                try table.coefficients(first, &l);
                if (i == 1) try eq(392.0 / 29.0, l[1]);
                if (i == 3) {
                    try eq(335.0 / 27.0, l[1]);
                    try eq(7.0 / 29.0, l[3]);
                    try eq(9.0 / 29.0, l[4]);
                }
                if (i == 4) {
                    try eq(190.0 / 14.0, l[1]);
                    try eq(3.0 / 14.0, l[3]);
                    const live = budget.used;
                    budget.limit = live + @sizeOf(@import("reg_fit.zig").Sum) * l.len;
                    try t.expectError(error.OutOfMemory, table.mean(first));
                    try t.expectEqual(live, budget.used);
                    budget.limit = limit;
                    try eq(case.mean[0], (try table.mean(first)).mean);
                }
            }
        }
    }
}

test "engine models SAS slices skip absent cells and keep family denominators separate" {
    const vary = [_][]const Level{
        &.{.{ .column = 1, .rank = 0 }}, &.{.{ .column = 1, .rank = 1 }}, &.{.{ .column = 1, .rank = 2 }},
    };
    for ([_]Layout{ .complete, .gap, .singleton }) |layout| {
        const ds = try data(layout);
        defer ds.deinit();
        var budget = Budget{ .parent = t.allocator, .limit = 128 * 1024 };
        defer std.debug.assert(budget.used == 0);
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 2 });
        defer input.deinit();
        const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
        defer a.deinit();
        const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
        defer b.deinit();
        for ([_]?usize{ null, 0, 1 }) |ref| {
            const classes = [_]design.Effect{ .{ .store = a, .reference = ref }, .{ .store = b, .reference = ref } };
            var rows = try design.Reader.open(&budget, &input, .{ .response = 3, .classes = &classes, .interactions = &.{.{ .classes = &classes }} });
            defer rows.deinit();
            var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
            defer fit.deinit();
            var table = try Margins.init(&rows, &fit, null, 0.05);
            defer table.deinit();
            const one = &[_]Level{.{ .column = 0, .rank = 0 }};
            try t.expectError(error.NoResidualDegrees, stream.Slice.init(&table, one, &vary, 0));
            try t.expectError(error.InvalidSetting, stream.Slice.init(&table, one, &.{ vary[0], vary[0] }, null));
            try t.expectError(error.InvalidSetting, stream.Slice.init(&table, one, &.{one}, null));
            var first = try stream.Slice.init(&table, one, &vary, null);
            defer first.deinit();
            if (layout == .singleton) {
                try t.expect(try first.joint() == null);
                try t.expectError(error.EmptyHypothesis, first.comparisons(.{ .method = .bon }));
                continue;
            }
            const gap = layout == .gap;
            const f = (try first.joint()).?;
            try t.expectEqual(@as(usize, if (gap) 1 else 2), f.df);
            try eq(if (gap) 18 else 21, f.residual_df.?);
            try eq(if (gap) 16.4693015914767 else 8.27757798735621, f.statistic);
            try eq(if (gap) 0.00073768993988 else 0.00223497211674, f.p_value);
            var family = try first.comparisons(.{ .method = .bon });
            defer family.deinit();
            try t.expectEqual(@as(usize, if (gap) 1 else 3), family.count);
            if (gap) try t.expectError(error.NonEstimable, family.difference(0, 1));
            const pair = try family.difference(0, 2);
            try eq(-6.2166666666667, pair.raw.estimate);
            try eq(if (gap) 0.00073768993989 else 0.00252844092168, pair.adjusted_p.?);
            const two = &[_]Level{.{ .column = 0, .rank = 1 }};
            var second = try stream.Slice.init(&table, two, &vary, null);
            defer second.deinit();
            const f2 = (try second.joint()).?;
            try eq(if (gap) 35.3420754965137 else 32.4893875012954, f2.statistic);
            var pair2 = try second.comparisons(.{ .method = .bon });
            defer pair2.deinit();
            try t.expectEqual(3, pair2.count);
            try eq(if (gap) 0.00440932361297 else 0.00511868154128, (try pair2.difference(0, 1)).adjusted_p.?);
            if (!gap) {
                var custom = try stream.Slice.init(&table, one, &vary, 13);
                defer custom.deinit();
                const f3 = (try custom.joint()).?;
                try eq(13, f3.residual_df.?);
                try eq(f.statistic, f3.statistic);
                try eq(0.00480303363907, f3.p_value);
                var cmp = try custom.comparisons(.{ .method = .bon });
                defer cmp.deinit();
                try eq(0.58027984403843, (try cmp.difference(0, 1)).adjusted_p.?);
                try t.expect(cmp.critical > family.critical);
                try eq(21, table.inf.tests.df.?);
                try eq(f.p_value, (try first.joint()).?.p_value);
            }
        }
    }
}

test "engine models crossed observed margins check omitted reference levels at the SAS tolerance" {
    for ([_]Layout{ .complete, .missing_y }) |layout| {
        const ds = try data(layout);
        defer ds.deinit();
        var budget = Budget{ .parent = t.allocator, .limit = 192 * 1024 };
        defer std.debug.assert(budget.used == 0);
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 3 });
        defer input.deinit();
        const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
        defer a.deinit();
        const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
        defer b.deinit();
        for ([_]?usize{ null, 0, 1 }) |ref| {
            const classes = [_]design.Effect{ .{ .store = a, .reference = ref }, .{ .store = b, .reference = ref } };
            var rows = try design.Reader.open(&budget, &input, .{ .response = 3, .numeric = &.{2}, .classes = &classes, .interactions = &.{ .{ .classes = &classes }, .{ .numeric = &.{ 2, 2 } } } });
            defer rows.deinit();
            var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
            defer fit.deinit();
            const missing = layout == .missing_y;
            const first = &[_]Level{.{ .column = 0, .rank = 0 }};
            const second = &[_]Level{.{ .column = 0, .rank = 1 }};
            const opts = [_]f64{ 1e-4, if (missing) 0.00030 else 0.00005, if (missing) 0.00033 else 0.00006 };
            for (opts, 0..) |tol, i| {
                var table = try Margins.initWithOptions(&rows, &fit, .{ .weighting = .observed, .singular = tol }, 0.05);
                defer table.deinit();
                if (i == 1 or (i == 0 and missing)) {
                    try t.expectError(error.NonEstimable, table.mean(first));
                } else {
                    const result = try table.mean(first);
                    try eq(if (missing) 16.8330083207674 else 16.8886790996179, result.mean);
                    try eq(if (missing) 0.75434544296874 else 0.79534430598557, result.se_eta);
                }
                if (i == 0 and missing) {
                    try t.expectError(error.NonEstimable, table.mean(second));
                } else {
                    try eq(if (missing) 22.5407040145969 else 22.2723900536389, (try table.mean(second)).mean);
                }
            }
        }
    }
}

fn workPeak(repeats: usize) !usize {
    const work = @import("../engine/work.zig");
    const ct = @import("../engine/column_table.zig");
    var budget = Budget{ .parent = t.allocator, .limit = 256 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "work.weighted");
    defer ds.deinit();
    for ([_][]const u8{ "a", "b", "x", "y", "f", "w" }) |name| _ = try ds.addColumn(name, .num);
    {
        var spool = work.Spool{};
        try spool.init(&budget, t.io, 48);
        defer spool.deinit();
        const src = try data(.missing_y);
        defer src.deinit();
        for (0..repeats) |_| for (0..29) |i| {
            const raw = try spool.reserve();
            for (0..4) |j| ct.writeF64(raw[j * 8 ..], src.row(i)[j].num);
            ct.writeF64(raw[32..], if (src.row(i)[0].num == 2) 2 else 1);
            ct.writeF64(raw[40..], if (src.row(i)[1].num == 2) 2 else 1);
        };
        try spool.install(ds);
    }
    if (repeats > 1) try t.expect(ds.work_file != null);
    var input = try stream.Reader.open(&budget, if (ds.work_file != null) .{ .work = ds } else .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4, 5 }, .roles = .{ .frequency = 4, .weight = 5 }, .max_batch = 5 });
    defer input.deinit();
    const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
    defer b.deinit();
    const classes = [_]design.Effect{ .{ .store = a, .reference = 1 }, .{ .store = b, .reference = 2 } };
    var rows = try design.Reader.open(&budget, &input, .{ .response = 3, .numeric = &.{2}, .classes = &classes, .interactions = &.{.{ .numeric = &.{ 2, 2 } }} });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    budget.peak = budget.used;
    const expected = [_][4]f64{
        .{ 15.860765137108, 21.9533158847356, 0.86477729337006, 0.41700366304236 },
        .{ 15.5806270131837, 21.6731777608113, 1.10658702524929, 0.57792419426512 },
        .{ 16.4766290827239, 22.5691798303515, 0.76348237494785, 0.44702430025793 },
        .{ 17.7441219725024, 22.3875, 1.19429365668806, 0.39270800758983 },
    };
    for ([_]stream.margins.Options{ .{}, .{ .at = &.{} }, .{ .weighting = .observed }, .{ .weighting = .bylevel } }, expected) |opts, ref| {
        var table = try Margins.initWithOptions(&rows, &fit, opts, 0.05);
        defer table.deinit();
        for (0..2) |i| {
            const result = try table.mean(&.{.{ .column = 0, .rank = i }});
            try eq(ref[i], result.mean);
            if (repeats == 1) try eq(ref[i + 2], result.se_eta);
        }
    }
    return budget.peak;
}

test "engine models weighted WORK population uses fixed memory as observations grow" {
    _ = try workPeak(1);
    try t.expectEqual(try workPeak(32), try workPeak(128));
}

test "engine models absent three-way slice never borrows another comparison family" {
    var budget = Budget{ .parent = t.allocator, .limit = 128 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "empty_slice");
    defer ds.deinit();
    for ([_][]const u8{ "a", "b", "c", "y" }) |name| _ = try ds.addColumn(name, .num);
    for (0..2) |i| for (0..2) |j| {
        if (i == 1 and j == 1) continue;
        for (0..2) |k| for (0..3) |r| {
            try ds.appendRow(&.{ num(i), num(j), num(k), num(2 * i + j + k + r) });
        };
    };
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 } });
    defer input.deinit();
    const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
    defer b.deinit();
    const c = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 2 });
    defer c.deinit();
    const axes = [_]design.Effect{ .{ .store = a }, .{ .store = b }, .{ .store = c } };
    var rows = try design.Reader.open(&budget, &input, .{ .response = 3, .intercept = false, .interactions = &.{.{ .classes = &axes }} });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    var table = try Margins.init(&rows, &fit, null, 0.05);
    defer table.deinit();
    const vary = [_][]const Level{ &.{.{ .column = 2, .rank = 0 }}, &.{.{ .column = 2, .rank = 1 }} };
    for (0..2) |i| {
        var slice = try stream.Slice.init(&table, &.{ .{ .column = 0, .rank = 1 }, .{ .column = 1, .rank = i } }, &vary, null);
        defer slice.deinit();
        if (i == 0) {
            try eq(1.5, (try slice.joint()).?.statistic);
        } else {
            try t.expect(try slice.joint() == null);
            try t.expectError(error.EmptyHypothesis, slice.comparisons(.{ .method = .bon }));
        }
    }
}
