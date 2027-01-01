const std = @import("std");
const t = std.testing;
const stream = @import("stream.zig");
const design = stream.design;
const glm = stream.glm;
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;
const Budget = @import("../engine/budget.zig").Budget;

fn sample(names: []const []const u8) !*Dataset {
    const ds = try Dataset.createOwned(t.allocator, "models");
    errdefer ds.deinit();
    for (names) |name| _ = try ds.addColumn(name, .num);
    return ds;
}

fn num(x: f64) Value {
    return .{ .num = x };
}

test "streamed cross omits empty and reference cells, retains observed zeros, and replays dense and sparse columns" {
    const ds = try sample(&.{ "a", "b", "x", "y" });
    defer ds.deinit();
    for (0..3) |a| for (0..4) |b| {
        if ((a == 0 and b == 3) or (a == 2 and b == 0)) continue;
        try ds.appendRow(&.{ num(@floatFromInt(a)), num(@floatFromInt(b)), num(@floatFromInt(b)), num(1) });
    };
    // The missing multiplier must not create an extra interaction column.
    try ds.appendRow(&.{ num(0), num(3), Value.missing, num(1) });
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 2 });
    defer input.deinit();
    var a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    var b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
    defer b.deinit();
    const factors = [_]design.Effect{ .{ .store = a, .reference = 1 }, .{ .store = b, .reference = 2 } };
    const terms = [_]design.Interaction{
        .{ .numeric = &.{ 2, 2 } },
        .{ .classes = &factors },
        .{ .numeric = &.{2}, .classes = &factors },
    };
    var reader = try design.Reader.open(&budget, &input, .{ .response = 3, .interactions = &terms });
    defer reader.deinit();
    try t.expectEqual(10, reader.width);
    const pairs = [_][2]usize{ .{ 0, 0 }, .{ 0, 1 }, .{ 2, 1 }, .{ 2, 3 } };
    for (pairs, 0..) |pair, i| {
        var decoded: [2]usize = undefined;
        try reader.blocks[2].ranks(terms[2], i, &decoded);
        try t.expectEqualSlices(usize, &pair, &decoded);
    }
    for ([_]bool{ false, true }) |dense| {
        reader.rewind();
        for (ds.rows.items[0..10], 0..) |row, i| {
            var expected = [_]f64{0} ** 10;
            expected[0] = 1;
            expected[1] = row[2].num * row[2].num;
            for (pairs, 0..) |pair, j| {
                if (pair[0] == @as(usize, @intFromFloat(row[0].num)) and pair[1] == @as(usize, @intFromFloat(row[1].num))) {
                    expected[2 + j] = 1;
                    expected[6 + j] = row[2].num;
                }
            }
            if (dense) {
                try t.expectEqualSlices(f64, &expected, (try reader.next()).?.x);
            } else {
                const sparse = (try reader.nextSparse()).?;
                try t.expectEqual(i + 1, sparse.source_number);
                var col: usize = 0;
                for (sparse.entries) |entry| {
                    try t.expect(entry.column >= col and entry.value != 0);
                    col = entry.column + 1;
                    try t.expectEqual(expected[entry.column], entry.value);
                    expected[entry.column] = 0;
                }
                for (expected) |v| try t.expectEqual(0, v);
            }
        }
        try t.expect(try reader.nextSparse() == null);
    }
}

test "streamed sparse cross indexes a thin subset of a large grid on disk" {
    const ds = try sample(&.{ "a", "b", "y" });
    defer ds.deinit();
    const n = 2003;
    for (0..n) |i| {
        const key = (i * 17) % n;
        try ds.appendRow(&.{ num(@floatFromInt(key)), num(@floatFromInt(n - 1 - key)), num(1) });
    }
    var budget = Budget{ .parent = t.allocator, .limit = 192 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 } });
    defer input.deinit();
    var a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    var b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
    defer b.deinit();
    const factors = [_]design.Effect{ .{ .store = a }, .{ .store = b } };
    var reader = try design.Reader.open(&budget, &input, .{
        .response = 2,
        .intercept = false,
        .interactions = &.{.{ .classes = &factors }},
    });
    defer reader.deinit();
    try t.expectEqual(n, reader.width);
    try t.expect(reader.blocks[0].cells.?.spool.written > 0);
    for (0..n) |i| {
        const row = (try reader.nextSparse()).?;
        try t.expectEqual(1, row.entries.len);
        try t.expectEqual(i * 17 % n, row.entries[0].column);
    }
    try t.expectEqual(0, reader.x.len);
    try t.expect(try reader.nextSparse() == null);
}

test "streamed binary logit agrees with resident weighted LOGISTIC and profiled score roots" {
    const ds = try sample(&.{ "x", "y", "f", "w" });
    defer ds.deinit();
    const y = [_]f64{ 0, 1, 0, 1, 1, 0, 1, 0 };
    const f = [_]f64{ 1, 1, 2, 2, 1, 3, 2, 1 };
    const w = [_]f64{ 0.5, 1, 2, 1, 0.5, 1, 1, 1 };
    var x: [16]f64 = undefined;
    for (0..8) |i| {
        const value = @as(f64, @floatFromInt(i)) - 3;
        x[2 * i ..][0..2].* = .{ 1, value };
        try ds.appendRow(&.{ num(value), num(y[i]), num(f[i]), num(w[i]) });
    }
    const resident = try @import("logistic_fit.zig").fitWeighted(ds.arena, &x, &y, 8, 2, &f, &w, .{ .gconv = 1e-20 });
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{
        .columns = &.{ 0, 1, 2, 3 },
        .roles = .{ .frequency = 2, .weight = 3 },
        .max_batch = 3,
    });
    defer input.deinit();
    var reader = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0} });
    defer reader.deinit();
    try t.expectError(error.NotConverged, glm.logistic(&reader, 1));
    var result = try glm.logistic(&reader, 25);
    defer result.deinit();
    try t.expectEqual(13, result.trials.?);
    try t.expectApproxEqAbs(@as(f64, 18.686950085869), result.deviance.?, 1e-10);
    try t.expectApproxEqAbs(@as(f64, 13.994948722556), result.criterion.pearson, 1e-10);
    for ([_]f64{ -0.486572537005, 0.076101961513 }, 0..) |value, i| {
        try t.expectApproxEqAbs(value, result.beta[i], 1e-10);
        try t.expectApproxEqAbs(resident.coefficients[i], result.beta[i], 1e-9);
        try t.expectApproxEqAbs(@sqrt(resident.covariance[3 * i]), result.se[i], 1e-9);
    }
}

test "streamed nonsaturated GLM slopes, Pearson scale and fixed-alpha NB2" {
    const ds = try sample(&.{ "x", "positive", "count" });
    defer ds.deinit();
    for ([_]f64{ 2, 4, 3, 7, 9 }, 0..) |v, i| try ds.appendRow(&.{ num(@as(f64, @floatFromInt(i)) - 2), num(v), num(if (i == 0) 0 else v) });
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 }, .max_batch = 1 });
    defer input.deinit();
    // Independent profiled score roots and variance estimates.
    for ([_]glm.Family{ .gamma_log, .inverse_gaussian_log, .{ .negative_binomial_log = 0.5 } }, [_][5]f64{
        .{ 1.4863948664589444, 0.3531411677949947, 0.11712848596066676, 0.0828223466929008, 0.06859541111719054 },
        .{ 1.4873570242639644, 0.35437822089964044, 0.13500255950918028, 0.09179582272101965, 0.01840046189663858 },
        .{ 1.25456442626111, 0.571250311015477, 0.4192344130282231, 0.29930912921852354, 1 },
    }) |family, expected| {
        const nb = family == .negative_binomial_log;
        var reader = try design.Reader.open(&budget, &input, .{ .response = if (nb) 2 else 1, .numeric = &.{0} });
        defer reader.deinit();
        var result = try glm.fit(&reader, .{ .family = family, .dispersion = if (nb) .unit else .pearson });
        defer result.deinit();
        for ([_]f64{ result.beta[0], result.beta[1], result.se[0], result.se[1], result.dispersion }, expected) |got, want|
            try t.expectApproxEqAbs(want, got, 1e-9);
        if (nb) {
            try t.expectApproxEqAbs(@as(f64, 2.5907322735195475), result.deviance.?, 1e-10);
            try t.expectApproxEqAbs(@as(f64, 1.8588762901167923), result.criterion.pearson, 1e-10);
        }
    }
}

test "streamed convergence is invariant to predictor units and grouped events match binary rows" {
    const ds = try sample(&.{ "x", "events", "trials", "binary" });
    defer ds.deinit();
    // Both groups have 8 trials. Odds are 1:3 and 3:1.
    for (0..2) |i| {
        const x = num(if (i == 0) 0 else 1e14);
        const events: usize = if (i == 0) 2 else 6;
        for (0..8) |j| try ds.appendRow(&.{
            x, if (j == 0) num(@floatFromInt(events)) else Value.missing, num(8), num(if (j < events) 1 else 0),
        });
    }
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 } });
    defer input.deinit();
    for ([_]bool{ true, false }) |grouped| {
        var reader = try design.Reader.open(&budget, &input, .{
            .response = if (grouped) 1 else 3,
            .trials = if (grouped) 2 else null,
            .numeric = &.{0},
        });
        defer reader.deinit();
        var result = try glm.logistic(&reader, 25);
        defer result.deinit();
        try t.expectEqual(16, result.trials.?);
        try t.expectApproxEqAbs(-@log(@as(f64, 3)), result.beta[0], 1e-10);
        try t.expectApproxEqAbs(@log(@as(f64, 9)), result.beta[1] * 1e14, 1e-10);
        try t.expectApproxEqAbs(@sqrt(@as(f64, 4.0 / 3.0)), result.se[1] * 1e14, 1e-10);
    }
    // Symmetric coding makes the intercept step exactly zero. The tiny
    // slope step still produces an order-one change in the predictor.
    const paired = try sample(&.{ "x", "events", "n" });
    defer paired.deinit();
    try paired.appendRow(&.{ num(-1e14), num(2), num(8) });
    try paired.appendRow(&.{ num(1e14), num(6), num(8) });
    var pair_input = try stream.Reader.open(&budget, .{ .memory = paired }, .{ .columns = &.{ 0, 1, 2 } });
    defer pair_input.deinit();
    var rows = try design.Reader.open(&budget, &pair_input, .{ .response = 1, .trials = 2, .numeric = &.{0} });
    defer rows.deinit();
    var fitted = try glm.logistic(&rows, 25);
    defer fitted.deinit();
    try t.expectApproxEqAbs(@log(@as(f64, 3)), fitted.beta[1] * 1e14, 1e-10);
}

test "streamed rejected GLM cases release memory and never return partial estimates" {
    const ds = try sample(&.{ "x", "binary", "invalid", "n", "zero", "fraction", "quasi" });
    defer ds.deinit();
    for (0..4) |i| {
        const binary = num(if (i < 2) 0 else 1);
        try ds.appendRow(&.{ num(@as(f64, @floatFromInt(i)) - 1.5), binary, num(3), num(2), num(0), num(0.5), num(if (i < 2) 1 else 2) });
    }
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4, 5, 6 } });
    defer input.deinit();
    const Case = struct { y: usize, x: usize = 0, trials: ?usize = null, family: glm.Family = .binomial_logit, err: anyerror };
    for ([_]Case{
        .{ .y = 1, .err = error.Separation },
        .{ .y = 1, .x = 2, .err = error.Singular },
        .{ .y = 4, .err = error.SingleOutcome },
        .{ .y = 6, .x = 1, .trials = 3, .err = error.Separation },
        .{ .y = 2, .trials = 3, .err = error.InvalidBinomial },
        .{ .y = 5, .trials = 3, .err = error.InvalidBinomial },
        .{ .y = 1, .trials = 4, .err = error.InvalidBinomial },
        .{ .y = 4, .family = .gamma_log, .err = error.NonPositiveResponse },
        .{ .y = 0, .family = .inverse_gaussian_log, .err = error.NonPositiveResponse },
        .{ .y = 5, .family = .{ .negative_binomial_log = 0.5 }, .err = error.InvalidCount },
        .{ .y = 1, .family = .{ .negative_binomial_log = 0 }, .err = error.InvalidDispersion },
        .{ .y = 1, .trials = 3, .family = .poisson_log, .err = error.SchemaMismatch },
    }) |case| {
        var rows = try design.Reader.open(&budget, &input, .{ .response = case.y, .numeric = &.{case.x}, .trials = case.trials });
        defer rows.deinit();
        const used = budget.used;
        var diagnostics: glm.Diagnostics = .{};
        try t.expectError(case.err, glm.fit(&rows, .{ .family = case.family, .diagnostics = &diagnostics }));
        switch (case.err) {
            error.Separation => try t.expect(diagnostics.status == .separation),
            error.Singular => try t.expect(diagnostics.status == .singular),
            else => try t.expect(diagnostics.status == .failed),
        }
        try t.expectEqual(used, budget.used);
        try t.expectEqual(1, (try input.next()).?.source_number);
        input.rewind();
    }
    const slots = [_]usize{0} ** 40;
    var many = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &slots });
    defer many.deinit();
    const before = budget.used;
    budget.limit = before + 6500;
    try t.expectError(error.OutOfMemory, glm.logistic(&many, 25));
    try t.expectEqual(before, budget.used);
    try t.expectEqual(1, (try input.next()).?.source_number);
}

test "streamed sparse Gaussian with interactions matches QR and solves a saturated design at unit scale" {
    const ds = try sample(&.{ "a", "b", "y" });
    defer ds.deinit();
    for ([_]f64{ 1, 2, 4, 8 }, 0..) |y, i| {
        try ds.appendRow(&.{ num(@floatFromInt(i / 2)), num(@floatFromInt(i % 2)), num(y) });
    }
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 } });
    defer input.deinit();
    var reader = try design.Reader.open(&budget, &input, .{
        .response = 2,
        .numeric = &.{ 0, 1 },
        .interactions = &.{.{ .numeric = &.{ 0, 1 } }},
    });
    defer reader.deinit();
    try t.expectError(error.NoResidualDegrees, glm.fit(&reader, .{ .family = .gaussian_identity, .dispersion = .pearson }));
    var sparse = try glm.fit(&reader, .{ .family = .gaussian_identity });
    defer sparse.deinit();
    try t.expectEqual(0, reader.x.len);
    var qr = try design.leastSquares(&reader);
    defer qr.deinit();
    for (sparse.beta, qr.beta, [_]f64{ 1, 3, 1, 3 }) |fitted, expected, exact| {
        try t.expectApproxEqAbs(expected, fitted, 1e-12);
        try t.expectApproxEqAbs(exact, fitted, 1e-12);
    }
    try t.expectApproxEqAbs(@as(f64, 2), sparse.se[3], 1e-12);
}

test "shared slope tests use residual degrees and a stable two-sided Student tail" {
    const ds = try sample(&.{ "x", "y" });
    defer ds.deinit();
    for ([_]f64{ 2, 2, 4, 8 }, 0..) |y, i| try ds.appendRow(&.{ num(@floatFromInt(i)), num(y) });
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 }, .max_batch = 1 });
    defer input.deinit();
    var reader = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0} });
    defer reader.deinit();
    var fit = try design.leastSquares(&reader);
    defer fit.deinit();
    const used = budget.used;
    const tests = try fit.coefficientTests(0.05);
    try t.expectEqual(@as(f64, 2), tests.df.?);
    // For two degrees of freedom, P(|T|>t) = 1 - t/sqrt(2+t*t).
    const slope = (try tests.coefficient(1, 0)).?;
    try t.expectApproxEqAbs(@sqrt(@as(f64, 10)), slope.statistic, 1e-11);
    try t.expectApproxEqAbs(@as(f64, 0.08712907082472315), slope.p_value, 1e-11);
    try t.expectApproxEqAbs(@as(f64, -0.7212365213498448), slope.lower, 1e-9);
    try t.expectApproxEqAbs(@as(f64, 4.721236521349844), slope.upper, 1e-9);
    const tail = (try tests.coefficient(1, fit.beta[1] - fit.se[1] * 1e8)).?;
    try t.expectApproxEqRel(@as(f64, 1e-16), tail.p_value, 1e-9);
    try t.expectEqual(slope.lower, tail.lower);
    try t.expectError(error.InvalidAlpha, fit.coefficientTests(0));
    try t.expectError(error.InvalidAlpha, fit.coefficientTests(1));
    try t.expectError(error.InvalidNullValue, tests.coefficient(0, std.math.nan(f64)));
    try t.expectError(error.InvalidColumn, tests.coefficient(2, 0));
    fit.aliased[1] = true;
    fit.se[0] = 0;
    try t.expect(try tests.coefficient(1, 0) == null);
    try t.expect(try tests.coefficient(0, 0) == null);
    fit.n = 2;
    try t.expectError(error.NoResidualDegrees, fit.coefficientTests(0.05));
    try t.expectEqual(used, budget.used);
}

test "logit coefficient tests borrow the fit and diagnostics reset after failures" {
    const ds = try sample(&.{ "x", "y" });
    defer ds.deinit();
    for (0..10) |i| try ds.appendRow(&.{ num(@floatFromInt(i)), num(if (i == 0 or i == 5 or i == 6) 1 else 0) });
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 }, .max_batch = 2 });
    defer input.deinit();
    var diagnostics: glm.Diagnostics = .{};
    var opts = glm.Options{ .family = .binomial_logit, .diagnostics = &diagnostics, .max_iterations = 1 };
    {
        var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0} });
        defer rows.deinit();
        try t.expectError(error.NotConverged, glm.fit(&rows, opts));
        try t.expect(diagnostics.status == .iteration_limit);
        try t.expectEqual(@as(usize, 1), diagnostics.iterations);
        try t.expect(diagnostics.scaled_step.? >= opts.tolerance);
        try t.expect(diagnostics.deviance.? > 0);
        opts.max_iterations = 0;
        try t.expectError(error.NotConverged, glm.fit(&rows, opts));
        try t.expect(diagnostics.deviance == null and diagnostics.scaled_step == null);
    }
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1 });
    defer rows.deinit();
    opts.max_iterations = 30;
    var fit = try glm.fit(&rows, opts);
    defer fit.deinit();
    try t.expect(diagnostics.status == .converged);
    try t.expectEqual(fit.iterations, diagnostics.iterations);
    try t.expectEqual(fit.deviance, diagnostics.deviance);
    try t.expectEqual(fit.criterion.pearson, diagnostics.pearson.?);
    try t.expect(diagnostics.scaled_step.? < opts.tolerance);
    const tests = try fit.coefficientTests(0.05);
    try t.expect(tests.df == null);
    const intercept = (try tests.coefficient(0, 0)).?;
    // Three events and seven non-events, beta = log(3/7), SE = sqrt(1/3 + 1/7).
    try t.expectApproxEqAbs(@as(f64, 0.21950281228300067), intercept.p_value, 1e-9);
    try t.expectApproxEqAbs(@as(f64, -2.1998015036697054), intercept.lower, 1e-8);
    try t.expectApproxEqAbs(@as(f64, 0.505205782895298), intercept.upper, 1e-8);
    const tail = (try tests.coefficient(0, fit.beta[0] + 10 * fit.se[0])).?;
    try t.expectApproxEqRel(@as(f64, 1.523970604832105e-23), tail.p_value, 1e-10);
}
