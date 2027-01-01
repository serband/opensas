const std = @import("std");
const t = std.testing;
const stream = @import("stream.zig");
const design = stream.design;
const Budget = @import("../engine/budget.zig").Budget;
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;

fn num(x: f64) Value {
    return .{ .num = x };
}
fn eq(x: f64, y: f64) !void {
    try t.expectApproxEqAbs(x, y, 1e-8);
}

fn sample() !*Dataset {
    const ds = try Dataset.createOwned(t.allocator, "rank");
    errdefer ds.deinit();
    for ([_][]const u8{ "g", "x", "z", "event", "n" }) |name| _ = try ds.addColumn(name, .num);
    for (1..4) |g| for (0..3) |j| {
        const x: f64 = @as(f64, @floatFromInt(j)) - 1;
        const event = 3 + 2 * g + 2 * j - 2 + (g + j - 1) % 3;
        try ds.appendRow(&.{ num(@floatFromInt(g)), num(x), num(2 * x), num(@floatFromInt(event)), num(20) });
    };
    return ds;
}

const Reference = struct { family: stream.glm.Family, slope: f64, se: f64, means: [9]f64, errors: [9]f64 };
// SAS OnDemand 9.4 M9, stream_rank.sas. GENMOD rounds its final
// Poisson step earlier than the default shared fit.
const cases = [_]Reference{
    .{ .family = .binomial_logit, .slope = 0.43574242482259, .se = 0.19375913287419, .means = .{ 0.21277309946335, 0.29472444374396, 0.39250245769827, 0.29862461734738, 0.39696826328653, 0.50440711942947, 0.39275593047675, 0.5, 0.60724406952683 }, .errors = .{ 0.35802413046664, 0.28628719377507, 0.33290334901761, 0.33700727565319, 0.26772411679587, 0.32382665846003, 0.32606538708211, 0.26225185429454, 0.32606538708211 } },
    .{ .family = .poisson_log, .slope = 0.25265123902253, .se = 0.14664296381678, .means = .{ 4.56282932347992, 5.87434248203238, 7.562829365244, 6.08377206097878, 7.83245616593719, 10.0837718731785, 7.60471507525238, 9.79057020617127, 12.6047148398636 }, .errors = .{ 0.29124749104962, 0.2369660094328, 0.2654976381896, 0.26633853568997, 0.2055821105478, 0.23790777716383, 0.2502056799898, 0.18420279824956, 0.21969701213425 } },
};

test "engine models ordered GLM aliases, original CLASS effects and saved SAS scores" {
    for (cases) |case| {
        for ([_]?usize{ null, 0, 2 }) |ref| try checkFit(case, ref);
    }
}

fn checkFit(case: Reference, ref: ?usize) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var budget = Budget{ .parent = t.allocator, .limit = 192 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample();
    defer ds.deinit();
    const trials: ?usize = if (case.family == .binomial_logit) 4 else null;
    {
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4 }, .max_batch = 2 });
        defer input.deinit();
        const groups = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
        defer groups.deinit();
        var reader = try design.Reader.open(&budget, &input, .{ .response = 3, .trials = trials, .numeric = &.{ 1, 2 }, .classes = &.{.{ .store = groups, .reference = ref }} });
        var owned = true;
        defer if (owned) reader.deinit();
        var fit = try stream.glm.fit(&reader, .{ .family = case.family, .rank_policy = .ordered, .covariance = true, .information = .observed });
        defer if (owned) fit.deinit();
        try t.expectEqual(4, fit.rank);
        try t.expectEqual(4, (try fit.criteria(.genmod)).parameters);
        try t.expect(fit.aliased[2] and std.math.isNan(fit.se[2]));
        try eq(0, fit.beta[2]);
        try t.expectApproxEqAbs(case.slope, fit.beta[1], 1e-7);
        try t.expectApproxEqAbs(case.se, fit.se[1], 1e-7);
        if (ref == null) try t.expect(fit.aliased[5]);
        {
            var inf = try fit.inference(0.05);
            defer inf.deinit();
            try t.expectError(error.NonEstimable, inf.covariance(2, 2));
            var row = [_]f64{ 0, 1, 0, 0, 0, 0 };
            try t.expectError(error.NonEstimable, inf.contrast(row[0..reader.width]));
            row[2] = 2;
            const slope = try inf.contrast(row[0..reader.width]);
            try eq(fit.beta[1], slope.estimate);
            try eq(fit.se[1], slope.se);
            var diag = try fit.diagnostics(&reader, .genmod);
            defer diag.deinit();
            var trace: f64 = 0;
            while (try diag.next(null)) |d| trace += d.leverage;
            try eq(4, trace);
        }
        const cls = try stream.effects.testEffect(&reader, &fit, .type_iii, 2);
        try t.expectEqual(2, cls.df);
        if (trials != null) {
            try t.expectApproxEqAbs(@as(f64, 5.05396015924274), cls.statistic.?, 2e-8);
            // Independent R glm and the Fisher matrix at convergence.
            try t.expectApproxEqAbs(@as(f64, 5.053960174838074), cls.statistic.?, 1e-10);
            try eq(0.07989994779244, cls.p_value.?);
        }
        try t.expectEqual(0, (try stream.effects.testEffect(&reader, &fit, .type_iii, 1)).df);
        try t.expectEqual(0, (try stream.effects.testEffect(&reader, &fit, .type_ii, 1)).df);
        var model = try stream.FittedModel.take(&reader, &fit);
        owned = false;
        defer model.deinit();
        try model.save(t.io, tmp.dir, "aliased.fit", .{});
    }
    try t.expectEqual(0, budget.used);
    var restored = try stream.FittedModel.restore(&budget, t.io, tmp.dir, "aliased.fit");
    defer restored.deinit();
    try t.expectEqual(2, (try stream.effects.storedTest(&restored, 2)).df);
    try t.expectEqual(0, (try stream.effects.storedTest(&restored, 1)).df);
    var margins = try stream.margins.Margins.stored(&restored, &.{ .{ .column = 1, .value = 0 }, .{ .column = 2, .value = 0 } }, 0.05);
    defer margins.deinit();
    const d = try margins.difference(&.{.{ .column = 0, .rank = 0 }}, &.{.{ .column = 0, .rank = 1 }});
    if (trials != null) {
        try eq(-0.45443426502086, d.estimate);
        try eq(0.39132237259087, d.se);
    }
    // Reorder predictors, omit responses, and reject an impossible
    // combination of x and z even when the active columns are valid.
    try ds.appendRow(&.{ num(1), num(1), num(7), Value.missing, Value.missing });
    var score_input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 2, 0, 1 }, .max_batch = 3 });
    defer score_input.deinit();
    var scorer = try restored.bind(&score_input, 0.05);
    defer scorer.deinit();
    for (case.means, case.errors) |mean, se| {
        const pred = (try scorer.next()).?.prediction orelse return error.MissingScore;
        try t.expectApproxEqAbs(mean, pred.mean, 5e-7);
        try t.expectApproxEqAbs(se, pred.se_eta, 1e-7);
    }
    try t.expect((try scorer.next()).?.prediction == null);
    try t.expect(try scorer.next() == null);
}

test "engine models ordered curvature, leverage and covariance match physically reduced fits" {
    const ds = try sample();
    defer ds.deinit();
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4 }, .max_batch = 2 });
    defer input.deinit();
    const families = [_]stream.glm.Family{ .gaussian_identity, .gamma_log, .inverse_gaussian_log, .{ .negative_binomial_log = 0.3 } };
    for (families) |family| {
        var full = try design.Reader.open(&budget, &input, .{ .response = 3, .numeric = &.{ 1, 2, 0 } });
        defer full.deinit();
        var reduced = try design.Reader.open(&budget, &input, .{ .response = 3, .numeric = &.{ 1, 0 } });
        defer reduced.deinit();
        const opts = stream.glm.Options{ .family = family, .information = .observed, .covariance = true };
        var ordered = opts;
        ordered.rank_policy = .ordered;
        var fit = try stream.glm.fit(&full, ordered);
        defer fit.deinit();
        var reference = try stream.glm.fit(&reduced, opts);
        defer reference.deinit();
        try t.expectEqual(3, fit.rank);
        try t.expect(fit.aliased[2]);
        try eq(fit.deviance.?, reference.deviance.?);
        try eq((try fit.criteria(.genmod)).aic, (try reference.criteria(.genmod)).aic);
        var a = try fit.inference(0.05);
        defer a.deinit();
        var b = try reference.inference(0.05);
        defer b.deinit();
        const active = [_]usize{ 0, 1, 3 };
        for (active, 0..) |x, i| {
            try eq(reference.beta[i], fit.beta[x]);
            for (active, 0..) |y, j| try eq(try b.covariance(i, j), try a.covariance(x, y));
        }
        var d = try fit.diagnostics(&full, .genmod);
        defer d.deinit();
        var sum: f64 = 0;
        while (try d.next(null)) |row| sum += row.leverage;
        try eq(3, sum);
    }
    var reader = try design.Reader.open(&budget, &input, .{ .response = 3, .numeric = &.{ 1, 2, 0 } });
    defer reader.deinit();
    const initial = budget.used;
    const options = stream.glm.Options{ .family = .poisson_log, .rank_policy = .ordered, .covariance = true };
    budget.limit = initial + 640;
    try t.expectError(error.OutOfMemory, stream.glm.fit(&reader, options));
    try t.expectEqual(initial, budget.used);
    budget.limit = 96 * 1024;
    var fitted = try stream.glm.fit(&reader, options);
    defer fitted.deinit();
    try t.expectEqual(3, fitted.rank);
}

test "engine models version one full-rank store still restores" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample();
    defer ds.deinit();
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4 } });
    defer input.deinit();
    var model = try stream.FittedModel.train(&budget, &input, .{ .response = 3, .numeric = &.{1} }, .{ .glm = .{ .family = .poisson_log } });
    defer model.deinit();
    // Reproduce the old layout, which predates numeric summaries.
    model.summary = null;
    try model.save(t.io, tmp.dir, "current", .{});
    const bytes = try tmp.dir.readFileAlloc(t.io, "current", t.allocator, .limited(65536));
    defer t.allocator.free(bytes);
    // The full-rank v1 and v2 payloads have identical fields.
    bytes["OpenSASFit".len] = 1;
    const end = bytes.len - 32;
    std.crypto.hash.sha2.Sha256.hash(bytes[0..end], bytes[end..][0..32], .{});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "previous", .data = bytes });
    var restored = try stream.FittedModel.restore(&budget, t.io, tmp.dir, "previous");
    defer restored.deinit();
    try t.expectEqualSlices(f64, model.fit.beta, restored.fit.beta);
}
