const std = @import("std");
const t = std.testing;
const stream = @import("stream.zig");
const design = stream.design;
const Budget = @import("../engine/budget.zig").Budget;
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;
const Model = stream.FittedModel;

fn num(v: f64) Value {
    return .{ .num = v };
}

fn sample() !*Dataset {
    const ds = try Dataset.createOwned(t.allocator, "sample");
    errdefer ds.deinit();
    for ([_][]const u8{ "x", "y", "count", "n", "f", "w" }) |name| _ = try ds.addColumn(name, .num);
    for ([_][6]f64{
        .{ -2, 2, 0, 10, 2, 2 }, .{ -1, 4, 4, 12, 1, 3 }, .{ 0, 3, 3, 10, 2, 1 },
        .{ 1, 7, 7, 10, 1, 2 },  .{ 2, 9, 9, 12, 1, 1 },
    }) |r| try ds.appendRow(&.{ num(r[0]), num(r[1]), num(r[2]), num(r[3]), num(r[4]), num(r[5]) });
    return ds;
}

const projection = stream.Plan{ .columns = &.{ 0, 1, 2, 3, 4, 5 }, .roles = .{ .frequency = 4, .weight = 5 }, .max_batch = 2 };
const binomial = design.Plan{ .response = 1, .numeric = &.{0}, .trials = 3 };

test "observed information and full likelihood match SAS 9.4 M9 weighted GENMOD and LOGISTIC" {
    const ds = try sample();
    defer ds.deinit();
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, projection);
    defer input.deinit();
    const Case = struct {
        family: stream.glm.Family,
        scale: design.likelihood_stats.Dispersion,
        ll: f64,
        full: f64,
        aic: f64,
        aicc: f64,
        bic: f64,
        cov: [3]f64,
    };
    // ODS ModelFit and CovB from tests/fixtures/stat/stream_likelihood.sas.
    const cases = [_]Case{
        .{ .family = .gaussian_identity, .scale = .pearson, .ll = -9.82489507031179, .full = -9.82489507031179, .aic = 23.6497901406235, .aicc = 26.6497901406235, .bic = 23.5416104387342, .cov = .{ 0.20237774003587, 0.05666576721004, 0.09714131521721 } },
        .{ .family = .gamma_log, .scale = .pearson, .ll = -8.56174095474569, .full = -8.56174095474569, .aic = 21.1234819094913, .aicc = 24.1234819094913, .bic = 21.015302207602, .cov = .{ 0.00992981561009, 0.00282801500319, 0.00484802475684 } },
        .{ .family = .inverse_gaussian_log, .scale = .pearson, .ll = -8.59978536950795, .full = -8.59978536950795, .aic = 21.1995707390159, .aicc = 24.1995707390159, .bic = 21.0913910371265, .cov = .{ 0.0165853821168, 0.00804302692914, 0.00708003483997 } },
        .{ .family = .{ .negative_binomial_log = 0.5 }, .scale = .unit, .ll = 14.4136605444119, .full = -13.6749010655389, .aic = 31.3498021310779, .aicc = 34.3498021310779, .bic = 31.2416224291885, .cov = .{ 0.11196734625494, -0.00984592045151, 0.07284891973367 } },
        .{ .family = .poisson_log, .scale = .unit, .ll = 22.0288625174717, .full = -20.9409681142404, .aic = 45.8819362284809, .aicc = 48.8819362284809, .bic = 45.7737565265915, .cov = .{ 0.0277461323072, -0.00687957122981, 0.01410312102115 } },
        .{ .family = .binomial_logit, .scale = .unit, .ll = -75.5299652387691, .full = -17.1460474745012, .aic = 38.2920949490025, .aicc = 41.2920949490025, .bic = 38.1839152471131, .cov = .{ 0.04295537504035, 0.00999278586208, 0.02405014223453 } },
        .{ .family = .gaussian_identity, .scale = .maximum_likelihood, .ll = -9.64724224213754, .full = -9.64724224213754, .aic = 25.2944844842751, .aicc = 33.2944844842751, .bic = 25.132214931441, .cov = .{ 0.14455552859705, 0.04047554800717, 0.06938665372658 } },
        .{ .family = .gamma_log, .scale = .maximum_likelihood, .ll = -8.42708689738523, .full = -8.42708689738523, .aic = 22.8541737947704, .aicc = 30.8541737947704, .bic = 22.6919042419364, .cov = .{ 0.00744512029593, 0.00212037252634, 0.00363492433297 } },
        .{ .family = .inverse_gaussian_log, .scale = .maximum_likelihood, .ll = -8.48805912134044, .full = -8.48805912134044, .aic = 22.9761182426808, .aicc = 30.9761182426808, .bic = 22.8138486898468, .cov = .{ 0.0127399819097, 0.00617821313404, 0.00543849455828 } },
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |c| {
        const count = c.family == .negative_binomial_log or c.family == .poisson_log;
        var reader = try design.Reader.open(&budget, &input, if (c.family == .binomial_logit) binomial else .{ .response = if (count) 2 else 1, .numeric = &.{0} });
        var transferred = false;
        defer if (!transferred) reader.deinit();
        var fit = try stream.glm.fit(&reader, .{ .family = c.family, .dispersion = c.scale, .information = .observed, .covariance = true });
        defer if (!transferred) fit.deinit();
        const ic = try fit.criteria(.genmod);
        const ll = fit.likelihood.?;
        for ([_]f64{ ll.log_likelihood.?, ll.full, ic.aic, ic.aicc.?, ic.bic }, [_]f64{ c.ll, c.full, c.aic, c.aicc, c.bic }) |actual, expected|
            try t.expectApproxEqAbs(expected, actual, 1e-6);
        {
            var inf = try fit.inference(0.05);
            defer inf.deinit();
            var cov: [4]f64 = undefined;
            try inf.covarianceMatrix(&cov);
            for (cov, [_]f64{ c.cov[0], c.cov[1], c.cov[1], c.cov[2] }) |actual, expected| try t.expectApproxEqAbs(expected, actual, 1e-7);
            for (fit.se, 0..) |se, i| try t.expectApproxEqAbs(se * se, cov[3 * i], 1e-11);
            var pass = try fit.diagnostics(&reader, .genmod);
            defer pass.deinit();
            while (try pass.next(null)) |_| {}
            const totals = try pass.summary();
            try t.expectApproxEqAbs(2.0, totals.leverage_sum, 1e-9);
            try t.expectApproxEqAbs(fit.deviance.?, totals.deviance, 1e-10);
        }
        if (c.family == .binomial_logit) {
            const logit = try fit.criteria(.logistic);
            try t.expectEqual(74.0, logit.observations);
            try t.expectApproxEqAbs(155.059930477538, logit.aic, 1e-10);
            try t.expectApproxEqAbs(159.668060663946, logit.bic, 1e-10);
            try t.expectApproxEqAbs(ic.aic, (try fit.criteria(.logistic_full)).aic, 1e-12);
        } else try t.expectError(error.InvalidFamily, fit.criteria(.logistic));

        var model = try Model.take(&reader, &fit);
        transferred = true;
        defer model.deinit();
        try model.save(t.io, tmp.dir, "fit", .{ .replace = true });
        var restored = try Model.restore(&budget, t.io, tmp.dir, "fit");
        defer restored.deinit();
        try t.expectEqualDeep(model.fit.family, restored.fit.family);
        try t.expectEqualDeep(ic, try restored.fit.criteria(.genmod));
        try t.expectEqualSlices(f64, model.fit.beta, restored.fit.beta);
        var loaded = try restored.fit.inference(0.05);
        defer loaded.deinit();
        try t.expectApproxEqAbs(c.cov[1], try loaded.covariance(0, 1), 1e-7);
    }
}

test "persistent model reloads after releasing all training state and matches SAS LOGISTIC INMODEL" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    {
        const ds = try sample();
        defer ds.deinit();
        var reader = try stream.Reader.open(&budget, .{ .memory = ds }, projection);
        defer reader.deinit();
        var model = try Model.train(&budget, &reader, binomial, .{ .glm = .{ .family = .binomial_logit, .information = .observed } });
        defer model.deinit();
        try model.save(t.io, tmp.dir, "logistic", .{});
        try t.expectError(error.PathAlreadyExists, model.save(t.io, tmp.dir, "logistic", .{}));
        try model.save(t.io, tmp.dir, "logistic", .{ .replace = true });
    }
    try t.expectEqual(0, budget.used);
    {
        var model = try Model.restore(&budget, t.io, tmp.dir, "logistic");
        defer model.deinit();
        try t.expectEqual(.observed, model.fit.information);
        try t.expectApproxEqAbs(159.668060663946, (try model.fit.criteria(.logistic)).bic, 1e-10);
        const ds = try Dataset.createOwned(t.allocator, "new");
        defer ds.deinit();
        _ = try ds.addColumn("X", .num);
        for ([_]Value{ num(-1.5), num(0.25), num(3), Value.missing }) |v| try ds.appendRow(&.{v});
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{0} });
        defer input.deinit();
        var scorer = try model.bind(&input, 0.05);
        defer scorer.deinit();
        for ([_]f64{ 0.24364723934731, 0.49527370751004, 0.84960140569642 }) |p|
            try t.expectApproxEqAbs(p, (try scorer.next()).?.prediction.?.mean, 1e-10);
        try t.expect((try scorer.next()).?.prediction == null);
        try t.expect(try scorer.next() == null);
        try model.save(t.io, tmp.dir, "again", .{});
    }
    try t.expectEqual(0, budget.used);
    budget.limit = 64;
    try t.expectError(error.OutOfMemory, Model.restore(&budget, t.io, tmp.dir, "again"));
    try t.expectEqual(0, budget.used);
    budget.limit = 96 * 1024;
    const data = try tmp.dir.readFileAlloc(t.io, "again", t.allocator, .limited(65536));
    defer t.allocator.free(data);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bad", .data = data[0 .. data.len - 1] });
    try t.expectError(error.CorruptStore, Model.restore(&budget, t.io, tmp.dir, "bad"));
    data[data.len - 1] ^= 1;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bad", .data = data });
    try t.expectError(error.CorruptStore, Model.restore(&budget, t.io, tmp.dir, "bad"));
    @memset(data[11..19], 0xff);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bad", .data = data });
    try t.expectError(error.CorruptStore, Model.restore(&budget, t.io, tmp.dir, "bad"));
    data[10] = 255;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bad", .data = data });
    try t.expectError(error.VersionMismatch, Model.restore(&budget, t.io, tmp.dir, "bad"));
}

test "likelihood Pearson scale affects the GENMOD kernel but leaves discrete full likelihood unchanged" {
    const ds = try sample();
    defer ds.deinit();
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, projection);
    defer input.deinit();
    for ([_]stream.glm.Family{ .poisson_log, .binomial_logit }) |family| {
        const binary = family == .binomial_logit;
        var reader = try design.Reader.open(&budget, &input, if (binary) binomial else .{ .response = 2, .numeric = &.{0} });
        defer reader.deinit();
        try t.expectError(error.InvalidDispersion, stream.glm.fit(&reader, .{ .family = family, .dispersion = .maximum_likelihood }));
        var fit = try stream.glm.fit(&reader, .{ .family = family, .dispersion = .pearson });
        defer fit.deinit();
        const ll = fit.likelihood.?;
        try t.expectApproxEqAbs(if (binary) @as(f64, -137.806179220928) else 9.6387806330434, ll.log_likelihood.?, 1e-7);
        try t.expectApproxEqAbs(if (binary) @as(f64, -17.1460474745012) else -20.9409681142404, ll.full, 1e-7);
        if (binary) try t.expectApproxEqAbs(155.059930477538, (try fit.criteria(.logistic)).aic, 1e-10);
    }
}

test "persistent model keeps dropped columns and uses rank for Gaussian ML penalties" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    {
        const ds = try sample();
        defer ds.deinit();
        var reader = try stream.Reader.open(&budget, .{ .memory = ds }, projection);
        defer reader.deinit();
        var model = try Model.train(&budget, &reader, .{ .response = 1, .numeric = &.{ 0, 0 } }, .least_squares);
        defer model.deinit();
        try model.save(t.io, tmp.dir, "qr", .{});
    }
    var restored = try Model.restore(&budget, t.io, tmp.dir, "qr");
    defer restored.deinit();
    try t.expect(restored.fit.aliased[2] and std.math.isNan(restored.fit.se[2]));
    const ic = try restored.fit.criteria(.genmod);
    try t.expectEqual(3, ic.parameters);
    try t.expectApproxEqAbs(25.2944844842751, ic.aic, 1e-8);
    var inf = try restored.fit.inference(0.05);
    defer inf.deinit();
    try t.expectError(error.NonEstimable, inf.predict(&.{ 1, 0, 1 }));
    const pred = try inf.predict(&.{ 1, 0, 0 });
    try t.expectApproxEqAbs(0.20237774003587, pred.se_mean * pred.se_mean, 1e-9);
}

test "persistent model refuses a session-only CLASS format without replacing an existing file" {
    const format = @import("../format.zig");
    const saved = format.userFormats();
    defer format.setUserFormats(saved);
    format.setUserFormats(&.{.{ .name = "bands", .is_char = false, .entries = &.{
        .{ .lo = -2, .hi = 0, .label = "low" }, .{ .lo = 1, .hi = 2, .label = "high" },
    } }});
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "prior", .data = "untouched" });
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample();
    defer ds.deinit();
    ds.setFormat("x", "bands.");
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, projection);
    defer input.deinit();
    const store = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer store.deinit();
    var model = try Model.train(&budget, &input, .{ .response = 1, .classes = &.{.{ .store = store, .reference = 0 }} }, .least_squares);
    defer model.deinit();
    try t.expectError(error.SessionFormat, model.save(t.io, tmp.dir, "prior", .{ .replace = true }));
    const contents = try tmp.dir.readFileAlloc(t.io, "prior", t.allocator, .limited(64));
    defer t.allocator.free(contents);
    try t.expectEqualStrings("untouched", contents);
}
