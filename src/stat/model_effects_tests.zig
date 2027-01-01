const std = @import("std");
const t = std.testing;
const stream = @import("stream.zig");
const design = stream.design;
const effects = stream.effects;
const selection = stream.model_selection;
const Margins = stream.margins.Margins;
const Budget = @import("../engine/budget.zig").Budget;
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;

fn num(x: f64) Value {
    return .{ .num = x };
}

fn sample(names: []const []const u8) !*Dataset {
    const ds = try Dataset.createOwned(t.allocator, "input");
    errdefer ds.deinit();
    for (names) |name| _ = try ds.addColumn(name, .num);
    return ds;
}

fn eq(expected: f64, value: f64) !void {
    try t.expectApproxEqAbs(expected, value, 1e-8);
}

const kinds = [_]effects.Kind{ .type_i, .type_ii, .type_iii };
const factorial = [_][3]f64{
    .{ 0, 0, 1 },  .{ 0, 0, 3 }, .{ 0, 0, 2 }, .{ 0, 1, 5 },  .{ 0, 1, 7 },
    .{ 1, 0, 4 },  .{ 1, 0, 6 }, .{ 1, 1, 9 }, .{ 1, 1, 11 }, .{ 1, 1, 13 },
    .{ 1, 1, 15 },
};

test "model effects SAS GLM unbalanced Type I II III and adjusted means" {
    try checkFactorial(&factorial, .{
        .{ 100.375757575757, 78.8491228070175, 5.68421052631581 },
        .{ 53.1157894736842, 78.8491228070175, 5.68421052631581 },
        .{ 51.1578947368421, 76.4210526315789, 5.68421052631581 },
    }, .{ 1, 1, 1 });
}

test "model effects multi-df unbalanced 3x2 factorial Type I/II/III SS" {
    // Cell counts A1..A3 x B1,B2 = [[2,1],[1,2],[2,2]].
    // Cell means = [[4,6],[8,12],[12,18]], N=10, df_error=4.
    const data = [_][3]f64{
        .{ 1, 1, 3 },  .{ 1, 1, 5 },  .{ 1, 2, 6 },
        .{ 2, 1, 8 },  .{ 2, 2, 11 }, .{ 2, 2, 13 },
        .{ 3, 1, 11 }, .{ 3, 1, 13 }, .{ 3, 2, 17 },
        .{ 3, 2, 19 },
    };
    // ss[type][effect]: rows Type I,II,III; columns A,B,A*B.
    const ss = [3][3]f64{
        .{ 2746.0 / 15.0, 300.0 / 7.0, 136.0 / 21.0 },
        .{ 16624.0 / 105.0, 300.0 / 7.0, 136.0 / 21.0 },
        .{ 3400.0 / 21.0, 36.0, 136.0 / 21.0 },
    };
    const dfs = [3]usize{ 2, 1, 2 };
    try checkFactorial(&data, ss, dfs);
}

fn checkFactorial(data: []const [3]f64, ss: [3][3]f64, dfs: [3]usize) !void {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "a", "b", "y" });
    defer ds.deinit();
    for (data) |r| try ds.appendRow(&.{ num(r[0]), num(r[1]), num(r[2]) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 }, .max_batch = 2 });
    defer input.deinit();
    const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
    defer b.deinit();
    for ([_]?usize{ 0, 1, null }) |ref| {
        const classes = [_]design.Effect{ .{ .store = a, .reference = ref }, .{ .store = b, .reference = ref } };
        const reversed = [_]design.Effect{ classes[1], classes[0] };
        var rows = try design.Reader.open(&budget, &input, .{ .response = 2, .classes = &classes, .interactions = &.{.{ .classes = &reversed }} });
        defer rows.deinit();
        var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
        defer fit.deinit();
        for (kinds, ss) |kind, values| {
            for (values, dfs, 0..) |want, df, i| {
                const test_result = try effects.testEffect(&rows, &fit, kind, i);
                try t.expectEqual(df, test_result.df);
                try eq(want, test_result.ss.?);
                try eq(want / @as(f64, @floatFromInt(df)) / fit.dispersion, test_result.statistic.?);
            }
        }
        if (data.len != factorial.len) continue;
        var table = try Margins.init(&rows, &fit, null, 0.05);
        defer table.deinit();
        const m0 = try table.mean(&low);
        const m1 = try table.mean(&high);
        try eq(4, m0.mean);
        try eq(8.5, m1.mean);
        try eq(0.87966443818624, m0.se_mean);
        try eq(0.83452296039627, m1.se_mean);
        const diff = try table.difference(&low, &high);
        try eq(-4.5, diff.estimate);
        try eq(0.00754253271774, diff.p_value.?);
        try eq(12, (try table.mean(&.{ .{ .column = 0, .rank = 1 }, .{ .column = 1, .rank = 1 } })).mean);
        try t.expectError(error.InvalidRank, table.mean(&.{.{ .column = 0, .rank = 2 }}));
        try t.expectError(error.InvalidSetting, table.mean(&.{.{ .column = 2, .rank = 0 }}));
    }
}

const low = [_]stream.margins.Level{.{ .column = 0, .rank = 0 }};
const high = [_]stream.margins.Level{.{ .column = 0, .rank = 1 }};

test "model effects GENMOD Poisson Type III Wald tests and inverse-linked means after restore" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        const ds = try sample(&.{ "a", "b", "y" });
        defer ds.deinit();
        for (factorial) |r| try ds.appendRow(&.{ num(r[0]), num(r[1]), num(r[2]) });
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 } });
        defer input.deinit();
        const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
        defer a.deinit();
        const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
        defer b.deinit();
        const classes = [_]design.Effect{ .{ .store = a, .reference = 1 }, .{ .store = b, .reference = 0 } };
        var model = try stream.FittedModel.train(&budget, &input, .{ .response = 2, .classes = &classes, .interactions = &.{.{ .classes = &classes }} }, .{ .glm = .{ .family = .poisson_log } });
        defer model.deinit();
        try model.save(t.io, tmp.dir, "poisson", .{});
    }
    var restored = try stream.FittedModel.restore(&budget, t.io, tmp.dir, "poisson");
    defer restored.deinit();
    try t.expectError(error.UnsupportedTypeIV, effects.storedTypeIV(&restored, 0));
    for ([_]f64{ 6.98505274768316, 10.5087529813458, 0.13427337838185 }, [_]f64{ 0.00821932307424, 0.00118810406975, 0.71404175995505 }, 0..) |chi, p, i| {
        const test_value = try effects.storedTest(&restored, i);
        try eq(chi, test_value.statistic.?);
        try eq(p, test_value.p_value.?);
        try t.expect(test_value.ss == null);
    }
    var table = try Margins.stored(&restored, &.{}, 0.05);
    defer table.deinit();
    const m = try table.mean(&low);
    try eq(1.24245332490561, m.eta);
    try eq(3.46410161517798, m.mean);
    try eq(0.86602540378779, m.se_mean);
    try eq(2.12221918969198, m.lower);
    try eq(5.65445834179852, m.upper);
    try eq(7.74596669241483, (try table.mean(&high)).mean);
    const diff = try table.difference(&low, &high);
    try eq(-0.80471895620543, diff.estimate);
    try eq(0.30448043177249, diff.se);
    try eq(0.00821932307424, diff.p_value.?);
    try eq(-1.40148963647673, diff.lower);
}

test "model effects SAS GLM group at zero versus estimated means at x average and explicit AT" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "a", "x", "y" });
    defer ds.deinit();
    for ([_][3]f64{ .{ 0, 0, 1 }, .{ 0, 1, 2 }, .{ 0, 2, 4 }, .{ 0, 4, 6 }, .{ 1, 0, 7 }, .{ 1, 2, 9 }, .{ 1, 3, 10 }, .{ 1, 4, 15 }, .{ 1, 5, 19 } }) |r|
        try ds.appendRow(&.{ num(r[0]), num(r[1]), num(r[2]) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 } });
    defer input.deinit();
    const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    const classes = [_]design.Effect{.{ .store = a, .reference = 0 }};
    var rows = try design.Reader.open(&budget, &input, .{ .response = 2, .numeric = &.{1}, .classes = &classes, .interactions = &.{.{ .numeric = &.{1}, .classes = &classes }} });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    for (kinds, [_][3]f64{
        .{ 170.94017094017, 90.0293973542381, 6.40387657903581 },
        .{ 90.8306794055201, 14.4166117336848, 6.40387657903581 },
        .{ 73.2828574707555, 14.4166117336849, 6.40387657903581 },
    }) |kind, values| for (values, 0..) |ss, index| {
        try eq(ss, (try effects.testEffect(&rows, &fit, kind, index)).ss.?);
    };
    var table = try Margins.init(&rows, &fit, null, 0.05);
    defer table.deinit();
    try eq(4, (try table.mean(&low)).mean);
    try eq(10.8963963963963, (try table.mean(&high)).mean);
    try eq(0.00197389263602, (try table.difference(&low, &high)).p_value.?);
    var at = try Margins.init(&rows, &fit, &.{.{ .column = 1, .value = 3 }}, 0.05);
    defer at.deinit();
    try eq(4.85714285714285, (try at.mean(&low)).mean);
    try eq(12.4729729729729, (try at.mean(&high)).mean);
    try eq(0.74021848533491, (try at.mean(&high)).se_mean);
    try t.expectError(error.InvalidSetting, Margins.init(&rows, &fit, &.{.{ .column = 0, .value = 3 }}, 0.05));
}

test "model selection SAS REG stepwise applies the same eligibility mask throughout and on final refit" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "x", "z", "w", "y" });
    defer ds.deinit();
    for (1..25) |i| try ds.appendRow(&.{ num(@floatFromInt(i)), num(@floatFromInt(i % 5)), num(@floatFromInt((7 * i) % 11)), num(@floatFromInt(2 * i + 3 * (i % 5) + i % 3)) });
    try ds.appendRow(&.{ num(5), num(3), Value.missing, num(99999) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 3 });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 3, .numeric = &.{ 0, 1, 2 } });
    defer rows.deinit();
    var result = try selection.select(&rows, .least_squares, .{ .entry = 0.05, .stay = 0.10 });
    defer result.deinit();
    try t.expectEqual(2, result.steps.items.len);
    for (result.steps.items, [_]f64{ 263.607460445778, 520.509827278103 }, 0..) |step, f, i| {
        try t.expect(step.entered and step.index == i and step.fit.rows == 24);
        try eq(f, step.comparison.statistic.?);
    }
    var model = try result.refit(&rows);
    defer model.deinit();
    try t.expectEqual(24, model.fit.rows);
    try t.expect(model.predictors[2] == null);
    try eq(result.final.sse.?, model.fit.criterion.sse);
    try t.expectError(error.StepLimit, selection.select(&rows, .least_squares, .{ .max_steps = 1 }));
    try t.expectError(error.InvalidThreshold, selection.select(&rows, .least_squares, .{ .entry = 0.5, .stay = 0.1 }));
}

test "model selection stepwise removes a proxy after both underlying terms enter" {
    // Dataset A: columns {intercept, u, v, u+v+w/2}; y=10+2u+3v+t/2.
    const d1 = [_]f64{
        1, -1, -1, -2.5, 1, 1, -1, -0.5, 1, -1, 1, -0.5, 1, 1, 1, 1.5,
        1, -1, -1, -1.5, 1, 1, -1, 0.5,  1, -1, 1, 0.5,  1, 1, 1, 2.5,
    };
    const y1 = [_]f64{ 5.5, 8.5, 10.5, 15.5, 5.5, 8.5, 10.5, 15.5 };

    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "u", "v", "proxy", "y" });
    defer ds.deinit();
    for (y1, 0..) |y, i| try ds.appendRow(&.{ num(d1[4 * i + 1]), num(d1[4 * i + 2]), num(d1[4 * i + 3]), num(y) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 } });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 3, .numeric = &.{ 0, 1, 2 } });
    defer rows.deinit();
    var stepwise = try selection.select(&rows, .least_squares, .{});
    defer stepwise.deinit();
    try t.expectEqualSlices(bool, &.{ true, true, false }, stepwise.active);
    try t.expectEqual(4, stepwise.steps.items.len);
    for (stepwise.steps.items, [_]usize{ 2, 1, 0, 2 }, 0..) |step, i, k| {
        try t.expect(step.index == i and step.entered == (k < 3));
    }
    var forward = try selection.select(&rows, .least_squares, .{ .direction = .forward, .entry = 0.15 });
    defer forward.deinit();
    try t.expectEqualSlices(bool, &.{ true, true, true }, forward.active);
    var back = try selection.select(&rows, .least_squares, .{ .direction = .backward });
    defer back.deinit();
    try t.expectEqualSlices(bool, stepwise.active, back.active);
    var forced = try selection.select(&rows, .least_squares, .{ .direction = .backward, .forced = &.{2} });
    defer forced.deinit();
    try t.expect(forced.active[2]);
    for ([_]selection.Options{ .{ .criterion = .aic }, .{ .criterion = .aicc }, .{ .criterion = .bic } }) |options| {
        var path = try selection.select(&rows, .least_squares, options);
        defer path.deinit();
        var last: f64 = std.math.inf(f64);
        try t.expect(path.steps.items.len > 0);
        for (path.steps.items) |step| {
            try t.expect(step.score < last);
            last = step.score;
        }
    }
}

test "model effects multi-df Poisson likelihood ratio and Wald test use distinct statistics" {
    // Invented balanced counts: 3 groups, 100 units each; events y = {10,20,30}.
    const n = [_]f64{ 100.0, 100.0, 100.0 };
    const y = [_]f64{ 10.0, 20.0, 30.0 };
    // MLE rates: group model y_i/n_i; intercept-only sum(y)/sum(n).
    const rate = [_]f64{ y[0] / n[0], y[1] / n[1], y[2] / n[2] };
    const null_rate = (y[0] + y[1] + y[2]) / (n[0] + n[1] + n[2]);
    // LR = 2 * sum_i y_i * ln(rate_i / null_rate), df = 3 - 1 = 2.
    var lr: f64 = 0.0;
    for (0..3) |i| lr += y[i] * @log(rate[i] / null_rate);
    lr *= 2.0;
    // Wald (df=2) for equality of group log-rates; contrasts beta_g = ln(rate_g)-ln(rate_0).
    // Poisson information gives Var(beta_g)=1/y_g and Cov(beta_2,beta_3)=1/y_0.
    const b2 = @log(rate[1] / rate[0]);
    const b3 = @log(rate[2] / rate[0]);
    const c11 = 1.0 / y[0] + 1.0 / y[1];
    const c22 = 1.0 / y[0] + 1.0 / y[2];
    const c12 = 1.0 / y[0];
    const det = c11 * c22 - c12 * c12;
    const wald = (c22 * b2 * b2 - 2.0 * c12 * b2 * b3 + c11 * b3 * b3) / det;
    // Equal-weight log LSmean = mean(log rates); response = ILINK = exp(log LSmean).
    const log_lsmean = (@log(rate[0]) + @log(rate[1]) + @log(rate[2])) / 3.0;
    const response = @exp(log_lsmean);

    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "a", "y", "f" });
    defer ds.deinit();
    for (y, 0..) |events, i| {
        try ds.appendRow(&.{ num(@floatFromInt(i)), num(1), num(events) });
        try ds.appendRow(&.{ num(@floatFromInt(i)), num(0), num(n[i] - events) });
    }
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 }, .roles = .{ .frequency = 2 } });
    defer input.deinit();
    const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .classes = &.{.{ .store = a, .reference = 0 }} });
    defer rows.deinit();
    var fit = try stream.glm.fit(&rows, .{ .family = .poisson_log, .covariance = true });
    defer fit.deinit();
    var table = try Margins.init(&rows, &fit, null, 0.05);
    defer table.deinit();
    try eq(response, (try table.mean(&.{})).mean);
    for (kinds, [_]f64{ lr, lr, wald }) |kind, chi| {
        const test_result = try effects.testEffect(&rows, &fit, kind, 0);
        try t.expectEqual(2, test_result.df);
        try eq(chi, test_result.statistic.?);
        try eq(@exp(-chi / 2), test_result.p_value.?);
    }
    var path = try selection.select(&rows, .{ .glm = .{ .family = .poisson_log } }, .{ .criterion = .aic });
    defer path.deinit();
    try t.expect(path.active[0] and path.steps.items.len == 1);
    try eq(lr - 4, path.initial.criteria.?.aic - path.final.criteria.?.aic);
    var bic = try selection.select(&rows, .{ .glm = .{ .family = .poisson_log } }, .{ .criterion = .bic });
    defer bic.deinit();
    try t.expect(!bic.active[0]);
}

test "model margins never average over a missing crossed cell" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "a", "b", "y" });
    defer ds.deinit();
    for ([_][3]f64{ .{ 1, 1, 1 }, .{ 1, 1, 3 }, .{ 1, 2, 5 }, .{ 1, 2, 7 }, .{ 2, 1, 9 }, .{ 2, 1, 11 } }) |v|
        try ds.appendRow(&.{ num(v[0]), num(v[1]), num(v[2]) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 } });
    defer input.deinit();
    const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
    defer b.deinit();
    for ([_]?usize{ 0, 1, null }) |ref| {
        const classes = [_]design.Effect{ .{ .store = a, .reference = ref }, .{ .store = b, .reference = ref } };
        var rows = try design.Reader.open(&budget, &input, .{ .response = 2, .classes = &classes, .interactions = &.{.{ .classes = &classes }} });
        defer rows.deinit();
        var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
        defer fit.deinit();
        var table = try Margins.init(&rows, &fit, null, 0.05);
        defer table.deinit();
        try eq(4, (try table.mean(&low)).mean);
        try t.expectError(error.NonEstimable, table.mean(&high));
        try eq(10, (try table.mean(&.{ .{ .column = 0, .rank = 1 }, .{ .column = 1, .rank = 0 } })).mean);
        try t.expectError(error.NonEstimable, table.mean(&.{ .{ .column = 0, .rank = 1 }, .{ .column = 1, .rank = 1 } }));
        if (ref == null) {
            var invalid = [_]f64{0} ** 8;
            invalid[7] = 1e-28;
            try t.expectError(error.NonEstimable, table.inf.contrast(&invalid));
        }
        try eq(64, (try effects.testEffect(&rows, &fit, .type_iii, 0)).ss.?);
        try eq(16, (try effects.testEffect(&rows, &fit, .type_iii, 1)).ss.?);
        const cross = try effects.testEffect(&rows, &fit, .type_iii, 2);
        try t.expect(cross.df == 0 and cross.p_value == null);
    }
}

test "model effects polynomial powers are separate for Type II but have selection hierarchy" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "x", "z", "y" });
    defer ds.deinit();
    for (1..25) |i| try ds.appendRow(&.{ num(@floatFromInt(i)), num(@floatFromInt(i % 5)), num(@floatFromInt(2 * i + 3 * (i % 5) + i % 3)) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 } });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 2, .numeric = &.{ 0, 1 }, .interactions = &.{.{ .numeric = &.{ 0, 0 } }} });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    for ([_]effects.Kind{ .type_ii, .type_iii }) |kind| {
        for ([_]f64{ 260.605902397994, 385.308800890135, 0.00013320999074 }, 0..) |ss, i| {
            const value = try effects.testEffect(&rows, &fit, kind, i);
            try eq(ss, value.ss.?);
            if (i == 2) try eq(0.9897576946274, value.p_value.?);
        }
    }
    try t.expectError(error.InvalidHierarchy, selection.select(&rows, .least_squares, .{ .forced = &.{2} }));
    const live = budget.used;
    const limit = budget.limit;
    budget.limit = live + 256;
    try t.expectError(error.OutOfMemory, selection.select(&rows, .least_squares, .{}));
    try t.expectEqual(live, budget.used);
    budget.limit = limit;
    var choice = try selection.select(&rows, .least_squares, .{ .criterion = .bic });
    defer choice.deinit();
    try t.expectEqualSlices(bool, &.{ true, true, false }, choice.active);
}

test "model effects small partial SS survives cancellation in large residual totals" {
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "x", "y" });
    defer ds.deinit();
    for ([_]f64{ -1, 1 }) |x| for ([_]f64{ -1e9, 1e9 }) |e| {
        try ds.appendRow(&.{ num(x), num(x + e) });
    };
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 } });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0} });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    for (kinds) |kind| try t.expectApproxEqAbs(4.0, (try effects.testEffect(&rows, &fit, kind, 0)).ss.?, 2e-6);
}

test "model margins distinguish mean of squares from square of means and AT overrides" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "x", "y", "f", "w" });
    defer ds.deinit();
    for ([_][4]f64{ .{ 0, 1, 1, 3 }, .{ 1, 2, 2, 1 }, .{ 2, 4, 1, 1 }, .{ 4, 8, 1, 1 } }) |v|
        try ds.appendRow(&.{ num(v[0]), num(v[1]), num(v[2]), num(v[3]) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .roles = .{ .frequency = 2, .weight = 3 } });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0}, .interactions = &.{.{ .numeric = &.{ 0, 0 } }} });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    var table = try Margins.init(&rows, &fit, null, 0.05);
    defer table.deinit();
    var at = try Margins.init(&rows, &fit, &.{}, 0.05);
    defer at.deinit();
    var l: [3]f64 = undefined;
    try table.coefficients(&.{}, &l);
    try eq(8.0 / 5.0, l[1]);
    try eq(22.0 / 5.0, l[2]);
    try at.coefficients(&.{}, &l);
    try eq(8.0 / 7.0, l[1]);
    try eq(64.0 / 49.0, l[2]);
}
