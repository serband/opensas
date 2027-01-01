//! GENMOD reference values from tests/fixtures/stat/stream_offsets.sas.
const std = @import("std");
const t = std.testing;
const stream = @import("stream.zig");
const design = stream.design;
const Budget = @import("../engine/budget.zig").Budget;
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;
const Model = stream.FittedModel;

fn num(x: f64) Value {
    return .{ .num = x };
}

fn near(expected: f64, actual: f64) !void {
    try t.expectApproxEqAbs(expected, actual, 2e-6);
}

fn rates() !*Dataset {
    const ds = try Dataset.createOwned(t.allocator, "rates");
    errdefer ds.deinit();
    for ([_][]const u8{ "x", "y", "time", "off", "duplicate" }) |name| _ = try ds.addColumn(name, .num);
    for ([_][3]f64{ .{ -1, 1, 1 }, .{ -1, 4, 2 }, .{ 0, 4, 1 }, .{ 0, 5, 2 }, .{ 1, 9, 2 }, .{ 1, 8, 1 }, .{ 1, 0, 3 }, .{ 1, 0, 6 } }) |r| {
        try ds.appendRow(&.{ num(r[0]), if (r[1] == 0) Value.missing else num(r[1]), num(r[2]), num(@log(r[2])), num(2 * r[0]) });
    }
    try ds.appendRow(&.{ num(0), num(99), Value.missing, Value.missing, num(0) });
    return ds;
}

const all = stream.Plan{ .columns = &.{ 0, 1, 2, 3, 4 }, .max_batch = 2 };

test "engine GLM offsets and exposure survive ordered aliases, diagnostics and held-out scoring" {
    for ([_]usize{ 96 * 1024, 8 * 1024 * 1024 }) |limit| {
        for ([_]design.Offset{ .{ .linear = 3 }, .{ .exposure = 2 } }) |o| {
            var budget = Budget{ .parent = t.allocator, .limit = limit };
            defer std.debug.assert(budget.used == 0);
            var tmp = t.tmpDir(.{});
            defer tmp.cleanup();
            const ds = try rates();
            defer ds.deinit();
            var input = try stream.Reader.open(&budget, .{ .memory = ds }, all);
            defer input.deinit();
            const plan = design.Plan{ .response = 1, .numeric = &.{ 0, 4 }, .offset = o };
            const opts = stream.glm.Options{ .family = .poisson_log, .covariance = true, .rank_policy = .ordered };
            {
                var rows = try design.Reader.open(&budget, &input, plan);
                defer rows.deinit();
                var fit = try stream.glm.fit(&rows, opts);
                defer fit.deinit();
                try t.expectEqual(6, fit.rows);
                try t.expectEqual(2, (try fit.criteria(.genmod)).parameters);
                try near(1.11376845694697, fit.beta[0]);
                try near(0.61678222499887, fit.beta[1]);
                try near(0.24099954223894, fit.se[1]);
                try near(2.28649377242154, fit.deviance.?);
                try near(-11.1451786919211, fit.likelihood.?.full);
                var diagnostics = try fit.diagnostics(&rows, .genmod);
                defer diagnostics.deinit();
                try near(-0.64375988719283, (try diagnostics.next(null)).?.residual);
                try near(1.19013341250804, (try diagnostics.next(null)).?.eta);
            }
            var model = try Model.train(&budget, &input, plan, .{ .glm = opts });
            defer model.deinit();
            try model.save(t.io, tmp.dir, "model", .{});
            var loaded = try Model.restore(&budget, t.io, tmp.dir, "model");
            defer loaded.deinit();
            var score_input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ o.column(), 4, 0 }, .max_batch = 1 });
            defer score_input.deinit();
            for ([_]*Model{ &model, &loaded }) |m| {
                var scores = try m.bind(&score_input, 0.05);
                defer scores.deinit();
                for (0..6) |_| _ = try scores.next();
                const a = (try scores.next()).?.prediction.?;
                const b = (try scores.next()).?.prediction.?;
                // M9 stops about 2.5e-7 relative from the score root.
                // Group totals obey a+b+c=31 and a*c=b*b
                // with c-a=12 (the signed first moment).
                try t.expectApproxEqRel(16.9312829103639, a.mean, 3e-7);
                try t.expectApproxEqRel(33.8625658207279, b.mean, 3e-7);
                try t.expectApproxEqAbs(16.93127875565984, a.mean, 1e-10);
                try t.expectApproxEqAbs(2 * a.mean, b.mean, 1e-12);
                try near(0.23254273136421, a.se_eta);
                try near(a.se_eta, b.se_eta);
                try t.expect((try scores.next()).?.prediction == null);
                try t.expect(try scores.next() == null);
            }
            var baseline = try Model.train(&budget, &input, .{ .response = 1, .offset = o }, .{ .glm = opts });
            defer baseline.deinit();
            try near(31.0 / 9.0, @exp(baseline.fit.beta[0]));
            try near(1.23676262901801, baseline.fit.beta[0]);
        }
    }
}

test "engine GLM raw exposure rejects invalid values and incompatible links" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    for ([_]f64{ 0, -1 }) |bad| {
        const ds = try rates();
        defer ds.deinit();
        try ds.appendRow(&.{ num(0), num(3), num(bad), Value.missing, num(0) });
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, all);
        defer input.deinit();
        var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .offset = .{ .exposure = 2 } });
        defer rows.deinit();
        try t.expectError(error.InvalidExposure, stream.glm.fit(&rows, .{ .family = .poisson_log }));
        try t.expectError(error.InvalidExposure, stream.glm.fit(&rows, .{ .family = .binomial_logit }));
        try t.expectError(error.InvalidExposure, design.leastSquares(&rows));
        rows.rewind();
        for (0..9) |_| _ = try rows.nextScore();
        try t.expectError(error.InvalidExposure, rows.nextScore());
    }
}

const observations = [_][4]f64{
    .{ -1, 0, 1, 1 }, .{ -1, 1, 2, 2 }, .{ -1, 9, 1, 1 }, .{ -1, 2, 2, 1 },
    .{ 0, 0, 1, 1 },  .{ 0, 2, 1, 2 },  .{ 0, 14, 2, 1 }, .{ 0, 4, 1, 1 },
    .{ 1, 1, 2, 1 },  .{ 1, 2, 1, 1 },  .{ 1, 19, 1, 2 }, .{ 1, 6, 1, 1 },
};

fn overdispersed(add: f64) !*Dataset {
    const ds = try Dataset.createOwned(t.allocator, "over");
    errdefer ds.deinit();
    for ([_][]const u8{ "x", "y", "w", "f" }) |name| _ = try ds.addColumn(name, .num);
    for (observations) |r| try ds.appendRow(&.{ num(r[0]), num(r[1] + add), num(r[2]), num(r[3]) });
    return ds;
}

const simple = design.Plan{ .response = 1, .numeric = &.{0} };

test "engine GLM identity, inverse and log links reproduce GENMOD and round-trip" {
    const ds = try overdispersed(1);
    defer ds.deinit();
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 }, .max_batch = 2 });
    defer input.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const Case = struct { family: stream.glm.Family, intercept: f64, slope: f64, se: f64, dev: f64, pearson: f64, ll: f64, phi: f64 };
    const checks = [_]Case{
        .{ .family = .poisson_identity, .intercept = 6, .slope = 2, .se = 0.84983658559879, .dev = 52.3296859404351, .pearson = 57.5833333333333, .ll = -45.6884599171751, .phi = 1 },
        .{ .family = .gamma_inverse, .intercept = 0.17950422529948, .slope = -0.05776901566243, .se = 0.05297959904385, .dev = 9.60835762435928, .pearson = 9.64228991670165, .ll = -32.6814894093974, .phi = 1.0 / 1.39203979891385 },
        .{ .family = .gaussian_log, .intercept = 1.75576283570102, .slope = 0.33313595923561, .se = 0.34875409527434, .dev = 372.290744568573, .pearson = 372.290744568573, .ll = -37.6358732222851, .phi = 5.56993913563977 * 5.56993913563977 },
    };
    for (checks) |c| {
        const opts = stream.glm.Options{ .family = c.family, .covariance = true, .information = .observed, .dispersion = if (c.family == .poisson_identity) .unit else .maximum_likelihood };
        var model = try Model.train(&budget, &input, simple, .{ .glm = opts });
        defer model.deinit();
        try model.save(t.io, tmp.dir, "family", .{ .replace = true });
        var loaded = try Model.restore(&budget, t.io, tmp.dir, "family");
        defer loaded.deinit();
        const fit = &loaded.fit;
        try near(c.intercept, fit.beta[0]);
        try near(c.slope, fit.beta[1]);
        try near(c.se, fit.se[1]);
        try near(c.dev, fit.deviance.?);
        try near(c.pearson, fit.criterion.pearson);
        try near(c.ll, fit.likelihood.?.full);
        if (c.family == .gaussian_log) {
            // GENMOD reports the standard deviation. At the Gaussian
            // maximum the variance equals the residual sum of squares / n.
            try near(@sqrt(c.phi), @sqrt(fit.dispersion));
            try t.expectApproxEqAbs(c.dev / 12, fit.dispersion, 1e-10);
        } else try near(c.phi, fit.dispersion);
        var inf = try fit.inference(0.05);
        defer inf.deinit();
        const p = try inf.predict(&.{ 1, 0 });
        try t.expect(p.lower < p.mean and p.upper > p.mean and p.se_mean > 0);
        if (c.family == .gamma_inverse) {
            try near(1 / c.intercept, p.mean);
            try near(p.se_eta / (c.intercept * c.intercept), p.se_mean);
            const wide = try inf.predict(&.{ 1, 2 });
            try t.expect(std.math.isInf(wide.upper));
            var rows = try design.Reader.open(&budget, &input, simple);
            defer rows.deinit();
            var raw = try stream.glm.fit(&rows, opts);
            defer raw.deinit();
            var diag = try raw.diagnostics(&rows, .genmod);
            defer diag.deinit();
            const first = (try diag.next(null)).?;
            try t.expect(first.residual < 0 and first.pearson < 0 and first.deviance < 0);
        }
    }
}

test "engine GLM invalid link boundaries and halved steps never publish a failed fit" {
    for ([_]stream.glm.Family{ .poisson_identity, .gamma_inverse, .gaussian_log }) |family| {
        if (family != .gaussian_log) {
            try t.expectError(error.InvalidMean, family.evaluate(1, 1, 0));
            try t.expectError(error.InvalidMean, family.response(-0.1));
        } else try t.expectError(error.InvalidMean, family.response(1000));
        const h = 1e-6;
        const left = try family.evaluate(3, 1, 0.7 - h);
        const right = try family.evaluate(3, 1, 0.7 + h);
        try t.expectApproxEqAbs((left.score - right.score) / (2 * h), try family.observed(3, 1, 0.7), 1e-8);
        try t.expectApproxEqAbs((left.deviance - right.deviance) / (4 * h), (try family.evaluate(3, 1, 0.7)).score, 1e-8);
    }
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "step");
    defer ds.deinit();
    _ = try ds.addColumn("x", .num);
    _ = try ds.addColumn("y", .num);
    for ([_]f64{ -1, 0, 1 }) |x| try ds.appendRow(&.{ num(x), num(if (x == 1) 100 else 1) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 } });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, simple);
    defer rows.deinit();
    var d = stream.glm.Diagnostics{};
    var opts = stream.glm.Options{ .family = .poisson_identity, .information = .observed, .diagnostics = &d, .max_iterations = 1 };
    try t.expectError(error.NotConverged, stream.glm.fit(&rows, opts));
    try t.expect(d.status == .iteration_limit and d.halvings > 0);
    opts.max_iterations = 100;
    var recovered = try stream.glm.fit(&rows, opts);
    defer recovered.deinit();
    try t.expect(d.status == .converged and d.halvings > 0);
    try near(33.3267326732671, recovered.beta[1]);
    try near(72.8610669071285, recovered.deviance.?);
    try near(3.36715508137119, recovered.se[1]);
}

const NB = struct {
    beta: [2]f64,
    alpha: f64,
    lower: f64,
    upper: f64,
    full: f64,
    deviance: f64,
    pearson: f64,
    aic: f64,
    bic: f64,
    // Lower triangle of the joint covariance in (intercept, slope, alpha) order.
    cov: [6]f64,
};
const reference = [_]NB{
    .{ .beta = .{ 1.55245835758571, 0.42153251998103 }, .alpha = 1.10055982032347, .lower = 0.40880725176816, .upper = 2.96284352313133, .full = -31.8579021881561, .deviance = 13.316959049456, .pearson = 10.8440507805316, .aic = 69.7158043763122, .bic = 71.1705243256762, .cov = .{ 0.11038653430421, -0.00762103760175, 0.1703308855422, -0.00006666340228, 0.00049357722303, 0.30923697438191 } },
    .{ .beta = .{ 1.55377625184565, 0.64142680776282 }, .alpha = 1.27017200773752, .lower = 0.51586493247804, .upper = 3.12744059087335, .full = -40.2756687366057, .deviance = 16.115919348169, .pearson = 14.4705038234515, .aic = 86.5513374732115, .bic = 88.6754880765181, .cov = .{ 0.08162732084486, 0.00030886082859, 0.12559530229252, -0.00096954180512, 0.00594801907139, 0.34098781226177 } },
};

fn checkNB(fit: *const design.Fit, c: NB) !void {
    const alpha = try fit.negativeBinomialAlpha(0.05);
    const criteria = try fit.criteria(.genmod);
    try t.expectEqual(3, criteria.parameters);
    try near(c.aic, criteria.aic);
    try near(c.bic, criteria.bic);
    try near(c.deviance, fit.deviance.?);
    try near(c.pearson, fit.criterion.pearson);
    try near(c.full, fit.likelihood.?.full);
    try near(c.alpha, alpha.estimate);
    try near(c.lower, alpha.lower);
    try near(c.upper, alpha.upper);
    try near(@sqrt(c.cov[5]), alpha.se);
    try near(1, fit.dispersion);
    var inf = try fit.inference(0.05);
    defer inf.deinit();
    for (0..2) |i| {
        try near(c.beta[i], fit.beta[i]);
        try near(@sqrt(c.cov[i * 2]), fit.se[i]);
        try t.expectApproxEqAbs(c.cov[i * 2], try inf.covariance(i, i), 1e-8);
        try t.expectApproxEqAbs(c.cov[3 + i], try inf.alphaCovariance(i), 1e-8);
    }
    try t.expectApproxEqAbs(c.cov[1], try inf.covariance(0, 1), 1e-8);
    const p = try inf.predict(&.{ 1, 1 });
    try near(@sqrt(c.cov[0] + 2 * c.cov[1] + c.cov[2]), p.se_eta);
    const wald = try inf.joint(&.{ 0, 1 }, &.{0});
    try near(c.beta[1] * c.beta[1] / c.cov[2], wald.statistic);
}

const nb_options = stream.glm.Options{ .family = .{ .negative_binomial_log = 0.5 }, .covariance = true, .information = .observed, .dispersion = .maximum_likelihood };
test "engine GLM joint NB2 inference, FREQ and precision WEIGHT match GENMOD before and after storage" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const ds = try overdispersed(0);
    defer ds.deinit();
    for (reference, 0..) |c, i| {
        var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
        defer std.debug.assert(budget.used == 0);
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .roles = if (i == 1) .{ .weight = 2, .frequency = 3 } else .{}, .max_batch = 3 });
        defer input.deinit();
        var model = try Model.train(&budget, &input, simple, .{ .glm = nb_options });
        defer model.deinit();
        try checkNB(&model.fit, c);
        try model.save(t.io, tmp.dir, "nb", .{ .replace = true });
        var loaded = try Model.restore(&budget, t.io, tmp.dir, "nb");
        defer loaded.deinit();
        try checkNB(&loaded.fit, c);
        var rows = try design.Reader.open(&budget, &input, simple);
        defer rows.deinit();
        var opts = nb_options;
        opts.family = .{ .negative_binomial_log = 20 };
        opts.covariance = false;
        var lean = try stream.glm.fit(&rows, opts);
        defer lean.deinit();
        try near(c.alpha, lean.family.negative_binomial_log);
        try near(c.full, lean.likelihood.?.full);
        try t.expect(lean.factor == null);
        opts.dispersion = .unit;
        opts.family = lean.family;
        var fixed = try stream.glm.fit(&rows, opts);
        defer fixed.deinit();
        try near(c.full, fixed.likelihood.?.full);
        try t.expectEqual(2, (try fixed.criteria(.genmod)).parameters);
        try t.expectError(error.InvalidDispersion, fixed.negativeBinomialAlpha(0.05));
        try t.expect(fixed.se[1] < lean.se[1]);
    }
}

test "engine GLM control, fixed linear offsets and missing scoring columns" {
    const ds = try rates();
    defer ds.deinit();
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, all);
    defer input.deinit();
    // The SAS control excludes the three invalid exposures explicitly.
    // All six measured responses have a zero linear shift in this view.
    const control = try Dataset.createOwned(t.allocator, "control");
    defer control.deinit();
    _ = try control.addColumn("x", .num);
    _ = try control.addColumn("y", .num);
    for (0..6) |i| try control.appendRow(ds.row(i)[0..2]);
    var base = try stream.Reader.open(&budget, .{ .memory = control }, .{ .columns = &.{ 0, 1 } });
    defer base.deinit();
    var fit = try Model.train(&budget, &base, simple, .{ .glm = .{ .family = .poisson_log } });
    defer fit.deinit();
    try near(1.51923335064868, fit.fit.beta[0]);
    try near(0.61678219400343, fit.fit.beta[1]);
    try near(2.10095556987178, fit.fit.deviance.?);
    var linear = try Model.train(&budget, &input, .{ .response = 1, .offset = .{ .linear = 3 } }, .least_squares);
    defer linear.deinit();
    try near((31 - 3 * @log(@as(f64, 2))) / 6, linear.fit.beta[0]);
    try t.expectError(error.MissingPredictor, linear.bind(&base, 0.05));
    var scores = try linear.bind(&input, 0.05);
    defer scores.deinit();
    const first = (try scores.next()).?.prediction.?;
    const second = (try scores.next()).?.prediction.?;
    try near(@log(@as(f64, 2)), second.mean - first.mean);
    try near(first.se_eta, second.se_eta);
}

test "engine GLM NB2 refuses a Poisson boundary, unwinds failed fits and retries" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    for ([_]bool{ false, true }) |over| {
        const ds = try Dataset.createOwned(t.allocator, "intercept");
        defer ds.deinit();
        _ = try ds.addColumn("y", .num);
        for (if (over) [_]f64{ 0, 1, 2, 5 } else [_]f64{ 1, 2, 2, 3 }) |y| try ds.appendRow(&.{num(y)});
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{0} });
        defer input.deinit();
        var rows = try design.Reader.open(&budget, &input, .{ .response = 0 });
        defer rows.deinit();
        const used = budget.used;
        var opts = nb_options;
        var d = stream.glm.Diagnostics{};
        opts.diagnostics = &d;
        if (!over) {
            try t.expectError(error.DispersionBoundary, stream.glm.fit(&rows, opts));
            try t.expect(d.status == .failed);
            try t.expectEqual(used, budget.used);
            continue;
        }
        opts.max_iterations = 1;
        try t.expectError(error.NotConverged, stream.glm.fit(&rows, opts));
        try t.expectEqual(used, budget.used);
        opts.max_iterations = 100;
        opts.family = .{ .negative_binomial_log = 1e-5 };
        const saved = budget.limit;
        budget.limit = used + 16;
        try t.expectError(error.OutOfMemory, stream.glm.fit(&rows, opts));
        budget.limit = saved;
        try t.expectEqual(used, budget.used);
        var result = try stream.glm.fit(&rows, opts);
        defer result.deinit();
        try t.expect(d.status == .converged);
        try near(2, @exp(result.beta[0]));
        try t.expect(result.alpha_se.? > 0);
    }
}

fn nbPeak(repeats: usize) !usize {
    const work = @import("../engine/work.zig");
    const ct = @import("../engine/column_table.zig");
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "work.nb");
    defer ds.deinit();
    for ([_][]const u8{ "x", "y", "w", "f", "time", "duplicate" }) |name| _ = try ds.addColumn(name, .num);
    const time = [_]f64{ 1, 2, 2, 1, 1, 2, 1, 2, 2, 1, 1, 2 };
    {
        var spool = work.Spool{};
        try spool.init(&budget, t.io, 48);
        defer spool.deinit();
        for (0..repeats) |_| for (observations, time) |r, exposure| {
            const raw = try spool.reserve();
            for (r, 0..) |v, j| ct.writeF64(raw[8 * j ..], v);
            ct.writeF64(raw[32..], exposure);
            ct.writeF64(raw[40..], 2 * r[0]);
        };
        try spool.install(ds);
    }
    try t.expect(ds.work_file != null);
    var input = try stream.Reader.open(&budget, .{ .work = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4, 5 }, .roles = .{ .weight = 2, .frequency = 3 }, .max_batch = 5 });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{ 0, 5 }, .offset = .{ .exposure = 4 } });
    defer rows.deinit();
    budget.peak = budget.used;
    var opts = nb_options;
    opts.rank_policy = .ordered;
    var result = try stream.glm.fit(&rows, opts);
    defer result.deinit();
    // Independent R dnbinom optimum with exposure and precision weights.
    const k: f64 = @floatFromInt(repeats);
    try near(1.665311372076344, result.family.negative_binomial_log);
    try near(1.297870583963512, result.beta[0]);
    try near(0.847400067294331, result.beta[1]);
    try near(-41.933210149825932, result.likelihood.?.full / k);
    try near(0.698130152511715, result.alpha_se.? * @sqrt(k));
    try t.expectEqual(3, (try result.criteria(.genmod)).parameters);
    var inf = try result.inference(0.05);
    defer inf.deinit();
    try near(0.00974118969162881, (try inf.alphaCovariance(1)) * k);
    try t.expectError(error.NonEstimable, inf.alphaCovariance(2));
    try near(0.16699865673107159, (try inf.covariance(1, 1)) * k);
    return budget.peak;
}

test "engine GLM weighted NB2 with exposure and redundant slopes keeps constant WORK memory" {
    try t.expectEqual(try nbPeak(32), try nbPeak(128));
}
