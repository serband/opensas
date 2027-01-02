const std = @import("std");
const t = std.testing;
const stream = @import("stream.zig");
const design = stream.design;
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;
const Budget = @import("../engine/budget.zig").Budget;

fn num(x: f64) Value {
    return .{ .num = x };
}

fn chr(s: []const u8) Value {
    return .{ .str = s };
}

fn numeric(names: []const []const u8) !*Dataset {
    const ds = try Dataset.createOwned(t.allocator, "test");
    errdefer ds.deinit();
    for (names) |name| _ = try ds.addColumn(name, .num);
    return ds;
}

fn check(got: []const f64, want: []const f64, tolerance: f64) !void {
    try t.expectEqual(want.len, got.len);
    for (got, want) |value, expected| try t.expectApproxEqAbs(expected, value, tolerance);
}

// Reference values from tests/fixtures/stat/stream_diagnostics.sas.
test "model diagnostics REG uses single-copy deletion with FREQ and WEIGHT" {
    const ds = try numeric(&.{ "x", "y", "f", "w" });
    defer ds.deinit();
    for ([_][4]f64{ .{ 0, 1, 1, 1 }, .{ 1, 2.5, 2, 2 }, .{ 2, 2, 2, 1 }, .{ 3, 4.5, 1, 2 } }) |row|
        try ds.appendRow(&.{ num(row[0]), num(row[1]), num(row[2]), num(row[3]) });
    try ds.appendRow(&.{ num(1.5), Value.missing, num(1), num(1) });
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{
        .columns = &.{ 0, 1, 2, 3 },
        .roles = .{ .frequency = 2, .weight = 3 },
        .max_batch = 2,
    });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0} });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    try t.expectError(error.SchemaMismatch, fit.diagnostics(&rows, .logistic));
    var other = try design.Reader.open(&budget, &input, .{ .response = 0, .numeric = &.{1} });
    defer other.deinit();
    try t.expectError(error.SchemaMismatch, fit.diagnostics(&other, .reg));
    try t.expectError(error.SchemaMismatch, stream.FittedModel.take(&other, &fit));
    var pass = try fit.diagnostics(&rows, .reg);
    defer pass.deinit();
    try t.expectError(error.IncompleteRead, pass.summary());
    var changes: [2]f64 = undefined;
    try t.expectError(error.SchemaMismatch, pass.next(changes[0..1]));
    const expected = [_][9]f64{
        .{ -0.2162162162162, 0.40540540540541, -0.306335832427, -0.2684624220856, -0.3636363636364, 0.03199146894162, -0.2216755492607, 2.85125608733077, 0.70581431660544 },
        .{ 0.35135135135135, 0.2972972972973, 0.64757612580273, 0.59274897836382, 0.5, 0.08870967741935, 0.38554980047803, 2.02725526294725, 0.54256378107797 },
        .{ -1.0810810810811, 0.13513513513514, -1.2700012700019, -1.4237369936287, -1.25, 0.12600806451613, -0.5627814611134, 0.73206440050873, 0.85124409448776 },
        .{ 0.48648648648649, 0.72972972972973, 1.4457947920245, 1.81212134907786, 1.8, 2.82193548387096, 2.97761921947991, 1.49926789224189, 0.33648377291861 },
    };
    for (expected, 1..) |want, i| {
        const d = (try pass.next(&changes)).?;
        try t.expectEqual(i, d.source_number);
        try check(&.{ d.residual, d.leverage, d.standardized_pearson.?, d.rstudent.?, d.press_residual.?, d.cookd.?, d.dffits.?, d.covratio.?, d.residual_se.? }, &want, 1e-10);
        if (i == 2) try check(&changes, &.{ 0.3396, -0.1937 }, 0.00005);
    }
    try t.expect(try pass.next(null) == null);
    const totals = try pass.summary();
    try check(&.{ totals.n, totals.residual_df, totals.leverage_sum, totals.pearson }, &.{ 6, 4, 2, fit.criterion.sse }, 1e-10);
}

test "model diagnostics SAS M9 LOGISTIC and GENMOD use distinct deletion units" {
    const ds = try numeric(&.{ "x", "y", "n", "f", "w" });
    defer ds.deinit();
    for ([_]f64{ 1, 3, 4, 8 }, 1..) |y, i|
        try ds.appendRow(&.{ num(if (i <= 2) 0 else 1), num(y), num(10), num(@floatFromInt(1 + i % 2)), num(@floatFromInt(1 + i % 3)) });
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{
        .columns = &.{ 0, 1, 2, 3, 4 },
        .roles = .{ .frequency = 3, .weight = 4 },
        .max_batch = 1,
    });
    defer input.deinit();
    for ([_]bool{ true, false }) |logit| {
        var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0}, .trials = if (logit) 2 else null });
        defer rows.deinit();
        var fit = try stream.glm.fit(&rows, .{
            .family = if (logit) .binomial_logit else .poisson_log,
            .covariance = true,
            .dispersion = if (logit) .unit else .pearson,
        });
        defer fit.deinit();
        var changes: [2]f64 = undefined;
        if (logit) {
            var pass = try fit.diagnostics(&rows, .logistic);
            defer pass.deinit();
            const expected = [_][9]f64{
                .{ 0.28571428571429, -0.9857281161803, -1.0615308165223, 0.54412955465587, 0.38866396761134, 1.36032388663968, 1.51551164203782, -0.7376513774513, 0.50870348552426 },
                .{ 0.42857142857143, 1.60968727317107, 1.51017042624638, 3.40080971659919, 1.94331983805668, 4.53441295546559, 4.22393455436584, 1.84412844362837, -1.2717587138107 },
                .{ 0.25, -1.2909944487358, -1.2735228433101, 0.74074074074074, 0.55555555555556, 2.22222222222222, 2.17741598798821, 0, -0.6232627029985 },
                .{ 0.5, 1.82574185835055, 1.91328222538585, 6.66666666666667, 3.33333333333333, 6.66666666666666, 6.99398220731076, 0, 1.86978810899543 },
            };
            for (expected) |want| {
                const d = (try pass.next(&changes)).?;
                try check(&.{ d.leverage, d.pearson, d.deviance, d.c.?, d.cbar.?, d.difchisq.?, d.difdev.?, changes[0], changes[1] }, &want, 1e-9);
            }
            try t.expect(try pass.next(null) == null);
            try t.expectApproxEqAbs(2.0, (try pass.summary()).leverage_sum, 1e-10);
        }
        var pass = try fit.diagnostics(&rows, .genmod);
        defer pass.deinit();
        const d = (try pass.next(null)).?;
        try check(&.{ d.leverage, d.residual, d.pearson, d.deviance, d.standardized_pearson.?, d.standardized_deviance.?, d.cookd.? }, if (logit)
            &.{ 0.57142857142857, -0.8571428571923, -0.985728116227, -1.0615308165751, -1.5057245690856, -1.6215151064946, 1.51147098529858 }
        else
            &.{ 0.57142857142857, -0.8571428590698, -0.8894991815315, -0.9759173113046, -1.077631814349, -1.1823277240401, 0.77419355153136 }, 1e-8);
        while (try pass.next(null)) |_| {}
        const totals = try pass.summary();
        try check(&.{ totals.leverage_sum, totals.pearson, totals.deviance }, &.{ 2, fit.criterion.pearson, fit.deviance.? }, 1e-9);
        if (!logit) try check(&.{ totals.pearson_per_df.?, totals.deviance_per_df.? }, &.{ 1.5897, 1.5996 }, 0.00005);
    }
}

fn trainClass(budget: *Budget) !stream.FittedModel {
    const ds = try numeric(&.{"x"});
    defer ds.deinit();
    _ = try ds.addColumn("g", .char);
    _ = try ds.addColumn("y", .num);
    ds.setLen("g", 1);
    ds.setFormat("g", "$1.");
    for ([_]f64{ 1, 4, 4, 4, 5, 9 }, 0..) |y, i|
        try ds.appendRow(&.{ num(@floatFromInt(i % 3)), chr(if (i < 3) "A" else "B"), num(y) });
    var input = try stream.Reader.open(budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 } });
    defer input.deinit();
    var levels = try stream.ClassStore.build(budget, t.io, &input, .{ .column = 1 });
    defer levels.deinit();
    const classes = [_]design.Effect{.{ .store = levels, .reference = 0 }};
    const terms = [_]design.Interaction{.{ .numeric = &.{0}, .classes = &classes }};
    return stream.FittedModel.train(budget, &input, .{
        .response = 2,
        .numeric = &.{0},
        .classes = &classes,
        .interactions = &terms,
    }, .least_squares);
}

test "persistent model scores SAS PLM reference rows after training and levels are released" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var original = try trainClass(&budget);
        defer original.deinit();
        try checkClass(&budget, &original);
        try original.save(t.io, tmp.dir, "model", .{});
    }
    try t.expectEqual(0, budget.used);
    // Exercise failures after the QR factor, shared CLASS dictionary
    // and interaction descriptor have been read, including scratch buffers.
    for ([_]usize{ 1, 512, 1024, 2048, 4096 }) |bytes| {
        var small = Budget{ .parent = t.allocator, .limit = bytes };
        if (stream.FittedModel.restore(&small, t.io, tmp.dir, "model")) |restored| {
            var copy = restored;
            copy.deinit();
        } else |err| try t.expectEqual(error.OutOfMemory, err);
        try t.expectEqual(0, small.used);
    }
    var model = try stream.FittedModel.restore(&budget, t.io, tmp.dir, "model");
    defer model.deinit();
    try model.save(t.io, tmp.dir, "copy", .{});
    try checkClass(&budget, &model);
}

fn checkClass(budget: *Budget, model: *stream.FittedModel) !void {
    const ds = try numeric(&.{"X"});
    defer ds.deinit();
    _ = try ds.addColumn("G", .char);
    ds.setLen("G", 1);
    try ds.appendRow(&.{ num(3), chr("B") });
    try ds.appendRow(&.{ num(3), chr("A") });
    try ds.appendRow(&.{ num(3), chr("C") });
    try ds.appendRow(&.{ Value.missing, chr("A") });
    try ds.appendRow(&.{ num(3), chr(" ") });
    // The formatted dictionary reuses its scratch arena after its first lookup.
    _ = try model.encoding.plan.classes[0].store.lookup(chr("A"));
    const live = budget.used;
    for ([_]usize{ 1, 3 }) |batch| {
        var input = try stream.Reader.open(budget, .{ .memory = ds }, .{ .columns = &.{ 1, 0 }, .max_batch = batch });
        defer input.deinit();
        var scorer = try model.bind(&input, 0.05);
        defer scorer.deinit();
        for ([_]?f64{ 11, 6, null, null, null }, 1..) |want, number| {
            const row = (try scorer.next()).?;
            try t.expectEqual(number, row.source_number);
            if (want) |y| {
                const pred = row.prediction.?;
                try check(&.{ pred.mean, pred.se_mean }, &.{ y, 1.87082869338697 }, 1e-10);
            } else try t.expect(row.prediction == null);
        }
        try t.expect(try scorer.next() == null);
    }
    try t.expectEqual(live, budget.used);
    var incomplete = try stream.Reader.open(budget, .{ .memory = ds }, .{ .columns = &.{0} });
    defer incomplete.deinit();
    try t.expectError(error.MissingPredictor, model.bind(&incomplete, 0.05));
    const invalid = try numeric(&.{ "G", "x" });
    defer invalid.deinit();
    var wrong = try stream.Reader.open(budget, .{ .memory = invalid }, .{ .columns = &.{ 0, 1 } });
    defer wrong.deinit();
    try t.expectError(error.SchemaMismatch, model.bind(&wrong, 0.05));
}

fn trainCross(budget: *Budget) !stream.FittedModel {
    const ds = try numeric(&.{ "a", "b", "y", "n" });
    defer ds.deinit();
    // Reserve the rest for fitting. The smaller discovery allowance
    // forces both level maps and the observed cell index to disk.
    const limit = budget.limit;
    defer budget.limit = limit;
    budget.limit = 72 * 1024;
    for (0..521) |i| {
        const a: f64 = @floatFromInt(i);
        try ds.appendRow(&.{ num(a), num(520 - a), num(1 + @mod(a, 3)), num(4) });
    }
    var input = try stream.Reader.open(budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 4 });
    defer input.deinit();
    var a = try stream.ClassStore.build(budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    var b = try stream.ClassStore.build(budget, t.io, &input, .{ .column = 1 });
    defer b.deinit();
    try t.expect(a.diskBytes() != 0 and b.diskBytes() != 0);
    const factors = [_]design.Effect{ .{ .store = a }, .{ .store = b } };
    const terms = [_]design.Interaction{.{ .classes = &factors }};
    var reader = try design.Reader.open(budget, &input, .{
        .response = 2,
        .trials = 3,
        .intercept = false,
        .interactions = &terms,
    });
    errdefer reader.deinit();
    budget.limit = limit;
    var fit = try stream.glm.fit(&reader, .{ .family = .binomial_logit, .covariance = true });
    errdefer fit.deinit();
    const live = budget.used;
    budget.limit = live + 16;
    try t.expectError(error.OutOfMemory, stream.FittedModel.take(&reader, &fit));
    try t.expectEqual(live, budget.used);
    budget.limit = limit;
    return stream.FittedModel.take(&reader, &fit);
}

test "persistent model preserves spilled CLASS membership and sparse interaction columns" {
    var budget = Budget{ .parent = t.allocator, .limit = 192 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var original = try trainCross(&budget);
        defer original.deinit();
        try checkCross(&budget, &original);
        try t.expect(original.encoding.blocks[0].cells.?.spool.written > 0);
        try original.save(t.io, tmp.dir, "model", .{});
    }
    try t.expectEqual(0, budget.used);
    budget.limit = 75 * 1024;
    var model = try stream.FittedModel.restore(&budget, t.io, tmp.dir, "model");
    defer model.deinit();
    try model.save(t.io, tmp.dir, "copy", .{});
    try checkCross(&budget, &model);
}

fn checkCross(budget: *Budget, model: *stream.FittedModel) !void {
    try t.expect(model.encoding.blocks[0].cells.?.spool.written > 0);
    const ds = try numeric(&.{ "b", "a" });
    defer ds.deinit();
    try ds.appendRow(&.{ num(518), num(2) });
    try ds.appendRow(&.{ num(520), num(0) });
    try ds.appendRow(&.{ num(0), num(0) });
    try ds.appendRow(&.{ num(0), num(999) });
    var input = try stream.Reader.open(budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 }, .max_batch = 1 });
    defer input.deinit();
    const live = budget.used;
    const limit = budget.limit;
    budget.limit = live + 128;
    try t.expectError(error.OutOfMemory, model.bind(&input, 0.05));
    try t.expectEqual(live, budget.used);
    budget.limit = limit;
    var scorer = try model.bind(&input, 0.05);
    defer scorer.deinit();
    try t.expectApproxEqAbs(@as(f64, 0.75), (try scorer.next()).?.prediction.?.mean, 1e-10);
    try t.expectApproxEqAbs(@as(f64, 0.25), (try scorer.next()).?.prediction.?.mean, 1e-10);
    try t.expect((try scorer.next()).?.prediction == null);
    try t.expect((try scorer.next()).?.prediction == null);
    try t.expect(try scorer.next() == null);
}

test "model diagnostics unit leverage, aliases and zero deleted variance never invent changes" {
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    for ([_]bool{ true, false }) |saturated| {
        const ds = try numeric(&.{ "x", "y" });
        defer ds.deinit();
        try ds.appendRow(&.{ num(0), num(1) });
        try ds.appendRow(&.{ num(0), num(1) });
        try ds.appendRow(&.{ num(0), num(3) });
        try ds.appendRow(&.{ num(1), num(5) });
        if (!saturated) try ds.appendRow(&.{ num(1), num(5) });
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 } });
        defer input.deinit();
        var reader = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{ 0, 0 } });
        defer reader.deinit();
        var fit = try design.leastSquaresWithOptions(&reader, .{ .covariance = true });
        defer fit.deinit();
        var pass = try fit.diagnostics(&reader, .reg);
        defer pass.deinit();
        var changes: [3]f64 = undefined;
        while (try pass.next(&changes)) |d| {
            try t.expect(std.math.isNan(changes[2]));
            if (d.source_number == 3) {
                try t.expectEqual(0.0, d.deleted_mse.?);
                try t.expect(d.rstudent == null and d.dffits == null);
            }
            if (saturated and d.source_number == 4) {
                try t.expectEqual(1.0, d.leverage);
                try t.expect(d.cookd == null and d.press_residual == null and std.math.isNan(changes[0]));
            }
        }
        const summary = try pass.summary();
        try t.expectEqual(saturated, summary.press == null);
        try t.expectApproxEqAbs(2.0, summary.leverage_sum, 1e-10);
    }
}

test "model diagnostics GENMOD normal, gamma, inverse Gaussian and fixed NB2 match SAS M9" {
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try numeric(&.{ "x", "y", "count" });
    defer ds.deinit();
    for ([_]f64{ 2, 4, 3, 7, 9 }, 0..) |y, i|
        try ds.appendRow(&.{ num(@as(f64, @floatFromInt(i)) - 2), num(y), num(if (i == 0) 0 else y) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 } });
    defer input.deinit();
    // PRED H RESRAW RESCHI RESDEV STDRESCHI STDRESDEV COOKSD at x=-2,0,2.
    const results = [_][3][8]f64{
        .{
            .{ 1.6, 0.6, 0.4, 0.4, 0.4, 0.48507125007267, 0.48507125007267, 0.17647058823529 },
            .{ 5, 0.2, -2, -2, -2, -1.7149858514251, -1.7149858514251, 0.36764705882353 },
            .{ 8.4, 0.6, 0.6, 0.6, 0.6, 0.727606875109, 0.727606875109, 0.39705882352941 },
        },
        .{
            .{ 2.18171379646997, 0.6, -0.18171379647, -0.0832894748908, -0.0857211487291, -0.5028198932292, -0.5174999471178, 0.18962088377024 },
            .{ 4.42112820416251, 0.2, -1.4211282041625, -0.3214401705937, -0.3642593967701, -1.3721686081782, -1.5549559613496, 0.23535583615873 },
            .{ 8.9591836606925, 0.6, 0.0408163393075, 0.00455581008866, 0.00454890994831, 0.02750349843547, 0.02746184217773, 0.00056733181964 },
        },
        .{
            .{ 2.17842161015957, 0.72977088312047, -0.1784216101596, -0.0554925330578, -0.0579149278843, -0.7869626401604, -0.8213156264661, 0.83624324909011 },
            .{ 4.42538386133118, 0.2238228035352, -1.4253838613312, -0.1531106554579, -0.1859603102974, -1.2811813644078, -1.5560568489495, 0.23666535236374 },
            .{ 8.99000552913902, 0.45103942821571, 0.00999447086098, 0.000370783046, 0.00037057711213, 0.00368922317622, 0.00368717417201, 5.59130541924e-6 },
        },
        .{
            .{ 1.11858565571588, 0.48558700359942, -1.1185856557159, -0.8469753719486, -1.3330152332322, -1.1809046048419, -1.8585709565872, 0.65819527285243 },
            .{ 3.50630917251914, 0.22383778738995, -0.5063091725191, -0.1629578900372, -0.1698716566356, -0.1849690837019, -0.1928167127571, 0.0049334326483 },
            .{ 10.990847192139, 0.66211673421725, -1.990847192139, -0.2356234999509, -0.2502120667579, -0.4053547449825, -0.4304521770253, 0.16099352434441 },
        },
    };
    for ([_]stream.glm.Family{ .gaussian_identity, .gamma_log, .inverse_gaussian_log, .{ .negative_binomial_log = 0.5 } }, results) |family, expected| {
        const nb = family == .negative_binomial_log;
        var rows = try design.Reader.open(&budget, &input, .{ .response = if (nb) 2 else 1, .numeric = &.{0} });
        defer rows.deinit();
        var fit = try stream.glm.fit(&rows, .{ .family = family, .dispersion = if (nb) .unit else .pearson, .covariance = true });
        defer fit.deinit();
        var pass = try fit.diagnostics(&rows, .genmod);
        defer pass.deinit();
        while (try pass.next(null)) |d| {
            if (d.source_number % 2 == 0) continue;
            // SAS stops at a slightly different iterate for Gamma and NB2.
            const tol: f64 = if (nb or family == .gamma_log) 3e-5 else 1e-7;
            try check(&.{ d.mean, d.leverage, d.residual, d.pearson, d.deviance, d.standardized_pearson.?, d.standardized_deviance.?, d.cookd.? }, &expected[d.source_number / 2], tol);
        }
        const totals = try pass.summary();
        try check(&.{ totals.leverage_sum, totals.pearson, totals.deviance }, &.{ 2, fit.criterion.pearson, fit.deviance.? }, 1e-9);
    }
}

test "model diagnostics uncorrected totals and undefined zero variance" {
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    for ([_]bool{ false, true }) |constant| {
        const ds = try numeric(&.{ "x", "y" });
        defer ds.deinit();
        for ([_]f64{ 1, 2, 3 }) |x| try ds.appendRow(&.{ num(x), num(if (constant) 0 else 1) });
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 } });
        defer input.deinit();
        var reader = try design.Reader.open(&budget, &input, .{ .response = 1, .intercept = constant, .numeric = &.{0} });
        defer reader.deinit();
        var basic = try design.leastSquares(&reader);
        defer basic.deinit();
        try t.expectError(error.CovarianceUnavailable, basic.diagnostics(&reader, .reg));
        var fit = try design.leastSquaresWithOptions(&reader, .{ .covariance = true });
        defer fit.deinit();
        var pass = try fit.diagnostics(&reader, .reg);
        defer pass.deinit();
        while (try pass.next(null)) |d| {
            if (constant) try t.expect(d.cookd == null and d.standardized_pearson == null);
        }
        const totals = try pass.summary();
        if (constant) {
            try t.expect(totals.r_square == null and totals.adjusted_r_square == null);
        } else {
            try check(&.{ totals.r_square.?, totals.adjusted_r_square.? }, &.{ 6.0 / 7.0, 11.0 / 14.0 }, 1e-10);
        }
    }
}

test "fitted model does not treat unseen interaction levels as references at zero" {
    const ds = try numeric(&.{ "a", "b", "x", "y" });
    defer ds.deinit();
    for (0..8) |i| {
        try ds.appendRow(&.{ num(@floatFromInt(i % 2)), num(@floatFromInt(i / 2 % 2)), num(1), num(@floatFromInt(i)) });
    }
    var budget = Budget{ .parent = t.allocator, .limit = 128 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 } });
    defer input.deinit();
    var a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    var b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
    defer b.deinit();
    const factors = [_]design.Effect{ .{ .store = a, .reference = 0 }, .{ .store = b, .reference = 0 } };
    const terms = [_]design.Interaction{.{ .classes = &factors, .numeric = &.{2} }};
    var model = try stream.FittedModel.train(&budget, &input, .{ .response = 3, .interactions = &terms }, .{ .glm = .{ .family = .gaussian_identity } });
    defer model.deinit();
    const new = try numeric(&.{ "a", "b", "x" });
    defer new.deinit();
    try new.appendRow(&.{ num(1), num(9), num(0) });
    try new.appendRow(&.{ num(0), num(9), num(1) });
    try new.appendRow(&.{ num(0), num(1), num(0) });
    var fresh = try stream.Reader.open(&budget, .{ .memory = new }, .{ .columns = &.{ 0, 1, 2 } });
    defer fresh.deinit();
    var scorer = try model.bind(&fresh, 0.05);
    defer scorer.deinit();
    try t.expect((try scorer.next()).?.prediction == null);
    try t.expect((try scorer.next()).?.prediction == null);
    try t.expectApproxEqAbs(@as(f64, 3), (try scorer.next()).?.prediction.?.mean, 1e-10);
}

test "cancellation releases partial models and preserves the previous store" {
    const cancel = @import("../engine/cancel.zig");
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "model", .data = "previous contents" });
    {
        var original = try trainClass(&budget);
        defer original.deinit();
        for ([_]cancel.Point{ .model_write, .model_publish }) |point| {
            var token = cancel.Token{ .at = point, .skip = if (point == .model_write) 30 else 0 };
            const saved = cancel.bind(&token);
            defer _ = cancel.bind(saved);
            try t.expectError(error.QueryCanceled, original.save(t.io, tmp.dir, "model", .{ .replace = true }));
            const bytes = try tmp.dir.readFileAlloc(t.io, "model", t.allocator, .limited(100));
            defer t.allocator.free(bytes);
            try t.expectEqualStrings("previous contents", bytes);
            var it = tmp.dir.iterate();
            try t.expectEqualStrings("model", (try it.next(t.io)).?.name);
            try t.expect((try it.next(t.io)) == null);
        }
        try original.save(t.io, tmp.dir, "model", .{ .replace = true });
    }
    for ([_]usize{ 10, 30 }) |skip| {
        var token = cancel.Token{ .at = .model_read, .skip = skip };
        const saved = cancel.bind(&token);
        defer _ = cancel.bind(saved);
        try t.expectError(error.QueryCanceled, stream.FittedModel.restore(&budget, t.io, tmp.dir, "model"));
        try t.expectEqual(0, budget.used);
    }
    var restored = try stream.FittedModel.restore(&budget, t.io, tmp.dir, "model");
    defer restored.deinit();
    try checkClass(&budget, &restored);
}
