//! Reference fits in tests/fixtures/stat/stream_profiles.sas.
const std = @import("std");
const t = std.testing;
const stream = @import("stream.zig");
const design = stream.design;
const Budget = @import("../engine/budget.zig").Budget;
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;
const ct = @import("../engine/column_table.zig");
const work = @import("../engine/work.zig");
const profile = stream.profile;
const covariance = stream.robust.covariance;
const slope = profile.Parameter{ .coefficient = 1 };
const both = [_]f64{ 1, 0, 0, 1 };
const limits = [_]usize{ 96 * 1024, 8 * 1024 * 1024 };
const plan = design.Plan{ .numeric = &.{1}, .response = 2, .offset = .{ .exposure = 3 } };

fn num(x: f64) Value {
    return .{ .num = x };
}

fn near(expected: f64, actual: f64) !void {
    try t.expectApproxEqAbs(expected, actual, 2e-6);
}

// Deliberately interleave subjects, including across batches.
fn rates(budget: *Budget, repeats: usize) !*Dataset {
    const ds = try Dataset.createOwned(t.allocator, "work.rates");
    errdefer ds.deinit();
    for ([_][]const u8{ "id", "x", "y", "time", "w" }) |name| _ = try ds.addColumn(name, .num);
    // Force even the six-row fixture onto disk.
    var staging = Budget{ .parent = budget.allocator(), .limit = 1024 };
    var spool = work.Spool{};
    try spool.init(&staging, t.io, 40);
    defer spool.deinit();
    for ([_][5]f64{ .{ 1, -1, 1, 1, 1 }, .{ 2, -1, 4, 2, 2 }, .{ 3, 0, 5, 2, 1 }, .{ 1, 0, 4, 1, 2 }, .{ 2, 1, 9, 2, 1 }, .{ 3, 1, 8, 1, 2 } }) |r| {
        for (0..repeats) |i| {
            const raw = try spool.reserve();
            for (r, 0..) |x, j| ct.writeF64(raw[j * 8 ..], x);
            ct.writeF64(raw, r[0] + @as(f64, @floatFromInt(3 * i)));
        }
    }
    try spool.install(ds);
    return ds;
}

test "engine inference profile on WORK retains offset, recovers after failures" {
    for (limits) |limit| {
        var budget = Budget{ .parent = t.allocator, .limit = limit };
        defer std.debug.assert(budget.used == 0);
        const ds = try rates(&budget, 1);
        defer ds.deinit();
        var input = try stream.Reader.open(&budget, .{ .work = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4 }, .max_batch = 2 });
        defer input.deinit();
        var rows = try design.Reader.open(&budget, &input, plan);
        defer rows.deinit();
        var fit = try stream.glm.fit(&rows, .{ .family = .poisson_log, .covariance = true });
        defer fit.deinit();
        const original = fit.beta[1];
        const used = budget.used;
        try t.expectError(error.ProfileNotBracketed, profile.interval(&rows, &fit, slope, .{ .max_expansions = 1 }));
        try t.expectError(error.NotConverged, profile.interval(&rows, &fit, slope, .{ .max_iterations = 1 }));
        try t.expectError(error.NotConverged, profile.constrain(&rows, &fit, .{ .coefficient = 0 }, 1, .{ .fit_iterations = 1 }, null));
        try t.expectError(error.InvalidConstraint, profile.constrain(&rows, &fit, slope, std.math.nan(f64), .{}, null));
        budget.limit = used + 40;
        try t.expectError(error.OutOfMemory, profile.interval(&rows, &fit, slope, .{}));
        budget.limit = limit;
        try t.expectEqual(used, budget.used);
        const ci = try profile.interval(&rows, &fit, slope, .{});
        try near(0.16135757126824, ci.lower);
        try near(1.11478766471296, ci.upper);
        for ([_]f64{ ci.lower, ci.upper }) |b| {
            var beta: [2]f64 = undefined;
            const point = try profile.constrain(&rows, &fit, slope, b, .{}, &beta);
            try near(3.841458820694124, point.twice_drop);
            try near(@log(31 / (3 * (1 + @exp(b) + @exp(-b)))), beta[0]);
            try t.expectEqual(b, beta[1]);
        }
        const intercept = try profile.interval(&rows, &fit, .{ .coefficient = 0 }, .{});
        try near(0.68253638275195, intercept.lower);
        try near(1.48207320660888, intercept.upper);
        try t.expectEqual(original, fit.beta[1]);
        try near(1.64375988719283, @exp((try rows.nextSparse()).?.linearPredictor(fit.beta)));
    }
}

test "engine inference negative binomial profiles refit shape and mean separately" {
    var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "nb");
    defer ds.deinit();
    for ([_][]const u8{ "x", "y" }) |name| _ = try ds.addColumn(name, .num);
    for ([_]f64{ 0, 1, 9, 2, 0, 2, 14, 4, 1, 2, 19, 6 }, 0..) |y, i|
        try ds.appendRow(&.{ num(@as(f64, @floatFromInt(i / 4)) - 1), num(y) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 }, .max_batch = 3 });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0} });
    defer rows.deinit();
    var fit = try stream.glm.fit(&rows, .{ .family = .{ .negative_binomial_log = 1 }, .dispersion = .maximum_likelihood, .covariance = true });
    defer fit.deinit();
    const ci = try profile.interval(&rows, &fit, slope, .{});
    // M9 CICONV=1e-10 also matches independent R dnbinom roots.
    try t.expectApproxEqAbs(-0.4724907925964, ci.lower, 1e-8);
    try t.expectApproxEqAbs(1.32943970487788, ci.upper, 1e-8);
    const point = try profile.constrain(&rows, &fit, slope, ci.lower, .{}, null);
    try t.expect(point.nb_alpha.? > fit.family.negative_binomial_log);
    try t.expectError(error.InvalidDispersion, profile.constrain(&rows, &fit, .nb_alpha, 0, .{}, null));
    const shape = try profile.interval(&rows, &fit, .nb_alpha, .{});
    try near(0.40133048008293, shape.lower);
    try near(3.01143106955375, shape.upper);
    for ([_]f64{ shape.lower, shape.upper }) |v| try near(3.841458820694124, (try profile.constrain(&rows, &fit, .nb_alpha, v, .{}, null)).twice_drop);
}

test "engine inference weighted empirical covariance with unsorted WORK subjects spills" {
    for (limits) |limit| for ([_]usize{ 1, 1200 }) |repeats| {
        var budget = Budget{ .parent = t.allocator, .limit = limit };
        defer std.debug.assert(budget.used == 0);
        const ds = try rates(&budget, repeats);
        defer ds.deinit();
        var input = try stream.Reader.open(&budget, .{ .work = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4 }, .roles = .{ .weight = 4 }, .max_batch = 5 });
        defer input.deinit();
        var rows = try design.Reader.open(&budget, &input, plan);
        defer rows.deinit();
        var fit = try stream.glm.fit(&rows, .{ .family = .poisson_log, .covariance = true });
        defer fit.deinit();
        const n: f64 = @floatFromInt(repeats);
        var v: [4]f64 = undefined;
        _ = try covariance(&rows, &fit, t.io, null, &both, &v);
        try near(0.0963149527261, @sqrt(v[0] * n));
        try near(0.0037094895952, v[1] * n);
        try near(0.13113449205447, @sqrt(v[3] * n));
        const stats = try covariance(&rows, &fit, t.io, 0, &both, &v);
        try t.expectEqual(3 * repeats, stats.groups);
        if (limit == limits[0] and repeats > 1) {
            try t.expect(stats.strategy == .sorted and stats.spill_write > 0);
        } else try t.expect(stats.strategy == .hash);
        try near(0.01431943837045, @sqrt(v[0] * n));
        try near(0.00217538414299, v[1] * n);
        try t.expectEqual(v[1], v[2]);
        try near(0.16182522039485, @sqrt(v[3] * n));
        try t.expectError(error.InvalidColumn, covariance(&rows, &fit, t.io, 5, &both, &v));
    };
}

test "engine inference independent FREQ copies and repeated character subjects have different variances" {
    var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "freq");
    defer ds.deinit();
    for ([_][]const u8{ "x", "y", "freq" }) |name| _ = try ds.addColumn(name, .num);
    _ = try ds.addColumn("id", .char);
    ds.columns.items[3].len = 4;
    try ds.appendRow(&.{ num(0), num(0), num(2), .{ .str = "A " } });
    try ds.appendRow(&.{ num(3), num(1), num(1), .{ .str = "B" } });
    try ds.appendRow(&.{ num(1), num(1), num(1), .{ .str = "A" } });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .roles = .{ .frequency = 2 }, .max_batch = 1 });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0} });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    var v: [1]f64 = undefined;
    _ = try covariance(&rows, &fit, t.io, null, &.{ 0, 1 }, &v);
    try t.expectApproxEqAbs(1.0 / 216.0, v[0], 1e-14);
    const subjects = try covariance(&rows, &fit, t.io, 3, &.{ 0, 1 }, &v);
    try t.expectEqual(2, subjects.groups);
    try t.expectApproxEqAbs(1.0 / 162.0, v[0], 1e-14);
}

test "engine inference complete, quasi and near separation with explicit Firth option" {
    for ([_][6]f64{
        .{ 0, 10, -3.04452182577401, 6.08904365154803, 2.1469795632854, 3.5307553773944 },
        .{ 0, 6, -3.04452254865143, 3.41224766564505, 1.64876844226072, 14.3463637265602 },
        .{ 1, 9, -1.84582699582554, 3.69165399165109, 1.3031676757582, 12.9203428214446 },
    }, 0..) |expected, i| {
        var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
        defer std.debug.assert(budget.used == 0);
        const ds = try Dataset.createOwned(t.allocator, "groups");
        defer ds.deinit();
        for ([_][]const u8{ "x", "y", "n" }) |name| _ = try ds.addColumn(name, .num);
        for (0..2) |j| try ds.appendRow(&.{ num(@floatFromInt(j)), num(expected[j]), num(10) });
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 }, .max_batch = 1 });
        defer input.deinit();
        const spec = design.Plan{ .response = 1, .numeric = &.{0}, .trials = 2 };
        var rows = try design.Reader.open(&budget, &input, spec);
        defer rows.deinit();
        var d: stream.glm.Diagnostics = .{};
        var opts = stream.glm.Options{ .family = .binomial_logit, .covariance = true, .diagnostics = &d };
        if (i < 2) {
            try t.expectError(error.Separation, stream.glm.fit(&rows, opts));
            try t.expect(d.status == .separation);
            try t.expect(if (i == 0) d.separation == .complete else d.separation == .quasi);
        } else {
            var ml = try stream.glm.fit(&rows, opts);
            defer ml.deinit();
            try near(2 * @log(9.0), ml.beta[1]);
            try t.expect(d.separation == .none);
        }
        opts.firth = true;
        opts.max_iterations = 1;
        try t.expectError(error.NotConverged, stream.glm.fit(&rows, opts));
        try t.expect(d.status == .iteration_limit);
        opts.max_iterations = 100;
        var fit = try stream.glm.fit(&rows, opts);
        defer fit.deinit();
        try t.expect(d.status == .converged and d.separation == .none);
        try near(expected[2], fit.beta[0]);
        try near(expected[3], fit.beta[1]);
        try near(expected[4], fit.se[1]);
        const ic = try fit.criteria(.logistic);
        try near(expected[5], ic.minus2logl);
        try near(expected[5] + 4, ic.aic);
        try near(expected[5] + 2 * @log(20.0), ic.bic);
        try t.expectError(error.LikelihoodUnavailable, profile.interval(&rows, &fit, slope, .{}));
        try t.expectError(error.InvalidComparison, @import("model_comparison.zig").Snapshot.capture(&fit, .logistic));
        var v: [1]f64 = undefined;
        try t.expectError(error.UnsupportedCovariance, covariance(&rows, &fit, t.io, null, &.{ 0, 1 }, &v));
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var model = try stream.FittedModel.train(&budget, &input, spec, .{ .glm = opts });
        defer model.deinit();
        try model.save(t.io, tmp.dir, "firth", .{});
        var restored = try stream.FittedModel.restore(&budget, t.io, tmp.dir, "firth");
        defer restored.deinit();
        try t.expectEqual(ic, try restored.fit.criteria(.logistic));
        var scorer = try restored.bind(&input, 0.05);
        defer scorer.deinit();
        for (expected[0..2]) |events| {
            const prediction = (try scorer.next()).?.prediction.?;
            try t.expectApproxEqAbs((events + 0.5) / 11, prediction.mean, 1e-10);
        }
    }
}

test "engine inference non-saturated Firth uses all cross terms and the full likelihood" {
    var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "mixed");
    defer ds.deinit();
    for ([_][]const u8{ "x", "y", "n" }) |name| _ = try ds.addColumn(name, .num);
    for ([_]f64{ 1, 0, 50, 100, 9 }, 0..) |y, i|
        try ds.appendRow(&.{ num(@floatFromInt(i)), num(y), num(if (i == 0 or i == 4) 10 else 100) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 }, .max_batch = 2 });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0}, .trials = 2 });
    defer rows.deinit();
    var ml = try stream.glm.logistic(&rows, 100);
    defer ml.deinit();
    try near(3.89604130212406, ml.beta[1]);
    var fit = try stream.glm.fit(&rows, .{ .family = .binomial_logit, .firth = true });
    defer fit.deinit();
    try t.expectApproxEqAbs(-7.52799679081812, fit.beta[0], 6e-6);
    try t.expectApproxEqAbs(3.76399839540906, fit.beta[1], 3e-6);
    try near(0.47281047022211, fit.se[1]);
    try near(173.052822146012, (try fit.criteria(.logistic)).minus2logl);
    try near(30.2747984700013, (try fit.criteria(.logistic_full)).minus2logl);
}

test "engine inference fixed offset alone cannot separate and tiny weights retain Firth leverage" {
    var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "binary");
    defer ds.deinit();
    for ([_][]const u8{ "x", "y", "off", "w" }) |name| _ = try ds.addColumn(name, .num);
    try ds.appendRow(&.{ num(0), num(0), num(-3), num(1) });
    try ds.appendRow(&.{ num(1), num(1), num(3), num(1e-6) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 1 });
    defer input.deinit();
    {
        var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .offset = .{ .linear = 2 } });
        defer rows.deinit();
        var ml = try stream.glm.logistic(&rows, 100);
        defer ml.deinit();
        try near(0, ml.beta[0]);
    }
    input.roles.weight = 3;
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0} });
    defer rows.deinit();
    const opts = stream.glm.Options{ .family = .binomial_logit, .firth = true };
    var fit = try stream.glm.fit(&rows, opts);
    defer fit.deinit();
    try t.expectApproxEqAbs(-@log(3.0), fit.beta[0], 1e-10);
    try t.expectApproxEqAbs(@log(3.0 * 1.000002), fit.beta[1], 1e-10);
    try t.expectError(error.InvalidPenalty, stream.glm.fit(&rows, .{ .family = .poisson_log, .firth = true }));
    var singular = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{ 0, 0 } });
    defer singular.deinit();
    try t.expectError(error.Singular, stream.glm.fit(&singular, opts));
}

test "engine inference intercept-only, invalid mean and reduced rank constraints" {
    var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
    defer std.debug.assert(budget.used == 0);
    const ds = try rates(&budget, 1);
    defer ds.deinit();
    var input = try stream.Reader.open(&budget, .{ .work = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4 }, .max_batch = 1 });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 2 });
    defer rows.deinit();
    var fit = try stream.glm.fit(&rows, .{ .family = .poisson_identity, .covariance = true });
    defer fit.deinit();
    const intercept = profile.Parameter{ .coefficient = 0 };
    try t.expectError(error.InvalidMean, profile.constrain(&rows, &fit, intercept, 0, .{}, null));
    const point = try profile.constrain(&rows, &fit, intercept, 5, .{}, null);
    try t.expectEqual(0, point.rank);
    try near(2 * (31 * @log(31.0 / 30.0) - 1), point.twice_drop);
    var alias = try design.Reader.open(&budget, &input, .{ .response = 2, .numeric = &.{ 1, 1 } });
    defer alias.deinit();
    var deficient = try stream.glm.fit(&alias, .{ .family = .poisson_log, .rank_policy = .ordered, .covariance = true });
    defer deficient.deinit();
    try t.expectError(error.NonEstimable, profile.interval(&alias, &deficient, slope, .{}));
    var v: [1]f64 = undefined;
    try t.expectError(error.NonEstimable, covariance(&alias, &deficient, t.io, null, &.{ 0, 1, 0 }, &v));
    _ = try covariance(&alias, &deficient, t.io, null, &.{ 0, 1, 1 }, &v);
    try t.expect(v[0] > 0);
}

fn inferencePeak(repeats: usize) !usize {
    var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "work.growth");
    defer ds.deinit();
    for ([_][]const u8{ "x", "y", "n", "count" }) |name| _ = try ds.addColumn(name, .num);
    {
        var spool = work.Spool{};
        try spool.init(&budget, t.io, 32);
        defer spool.deinit();
        for (0..repeats) |_| for ([_]f64{ 1, 3, 2, 4 }, 0..) |count, j| {
            const raw = try spool.reserve();
            const x: f64 = @floatFromInt(j % 2);
            ct.writeF64(raw, x);
            ct.writeF64(raw[8..], x);
            ct.writeF64(raw[16..], 1);
            ct.writeF64(raw[24..], count);
        };
        try spool.install(ds);
    }
    try t.expect(ds.work_file != null);
    budget.peak = budget.used;
    var input = try stream.Reader.open(&budget, .{ .work = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 128 });
    defer input.deinit();
    {
        var rows = try design.Reader.open(&budget, &input, .{ .response = 3, .numeric = &.{0} });
        defer rows.deinit();
        var fit = try stream.glm.fit(&rows, .{ .family = .poisson_log, .covariance = true });
        defer fit.deinit();
        var beta: [2]f64 = undefined;
        _ = try profile.constrain(&rows, &fit, slope, 0, .{}, &beta);
        try near(@log(2.5), beta[0]);
        var v: [1]f64 = undefined;
        _ = try covariance(&rows, &fit, t.io, null, &.{ 0, 1 }, &v);
        try near(0.125 * (1.0 / (1.5 * 1.5) + 1.0 / (3.5 * 3.5)), v[0] * @as(f64, @floatFromInt(repeats)));
    }
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0}, .trials = 2 });
    defer rows.deinit();
    var fit = try stream.glm.fit(&rows, .{ .family = .binomial_logit, .firth = true, .covariance = true });
    defer fit.deinit();
    try near(2 * @log(@as(f64, @floatFromInt(4 * repeats + 1))), fit.beta[1]);
    try t.expectEqual(4 * repeats, fit.rows);
    return budget.peak;
}

test "engine inference fixed-width fits keep peak allocation constant as disk rows grow" {
    const small = try inferencePeak(1024);
    const large = try inferencePeak(16384);
    try t.expectEqual(small, large);
    try t.expect(large <= limits[0]);
}

test "engine inference a large variance with mixed outcomes is not separation" {
    var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "rare");
    defer ds.deinit();
    for ([_][]const u8{ "x", "y", "n", "w" }) |name| _ = try ds.addColumn(name, .num);
    try ds.appendRow(&.{ num(0), num(1), num(100000), num(1e-6) });
    try ds.appendRow(&.{ num(1), num(99999), num(100000), num(1e-6) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .roles = .{ .weight = 3 } });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0}, .trials = 2 });
    defer rows.deinit();
    var fit = try stream.glm.fit(&rows, .{ .family = .binomial_logit, .covariance = true });
    defer fit.deinit();
    try t.expect(fit.iterations > 8 and fit.se[1] > 1000);
    try near(2 * @log(99999.0), fit.beta[1]);
    var v = [_]f64{42};
    try t.expectError(error.TooFewSubjects, covariance(&rows, &fit, t.io, 2, &.{ 0, 1 }, &v));
    try t.expectEqual(42, v[0]);
}
