//! See tests/fixtures/stat/stream_selection.sas, SAS 9.4 M9.
const std = @import("std");
const t = std.testing;
const stream = @import("stream.zig");
const design = stream.design;
const select = stream.model_selection.select;
const Options = stream.model_selection.Options;
const Budget = @import("../engine/budget.zig").Budget;
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;
const ct = @import("../engine/column_table.zig");
const work = @import("../engine/work.zig");
const paths = stream.regularization;
const limits = [_]usize{ 96 * 1024, 8 * 1024 * 1024 };
const levels = [_]f64{ -1, 1 };
const split = stream.partition.Plan{ .roles = .{ .column = 3 }, .folds = .{ .split = 4 } };

fn num(v: f64) Value {
    return .{ .num = v };
}
fn near(expected: f64, actual: f64) !void {
    try t.expectApproxEqAbs(expected, actual, 1e-7);
}

test "engine selection hierarchy, forced prefix, score entry and Wald removal" {
    var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "work.ossel");
    defer ds.deinit();
    for ([_][]const u8{ "x", "z", "y", "events", "n" }) |name| _ = try ds.addColumn(name, .num);
    for (levels) |x| for (levels) |z| for ([_]f64{ -0.3, -0.1, 0.1, 0.3 }) |e| {
        try ds.appendRow(&.{ num(x), num(z), num(10 + 0.15 * x + 0.02 * z + 3 * x * z + e), num(10 + 6 * x * z), num(20) });
    };
    try ds.appendRow(&.{ num(1), Value.missing, num(999), num(16), num(20) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4 }, .max_batch = 3 });
    defer input.deinit();
    var plan = design.Plan{ .response = 2, .numeric = &.{ 0, 1 }, .interactions = &.{.{ .numeric = &.{ 0, 1 } }} };
    {
        var rows = try design.Reader.open(&budget, &input, plan);
        defer rows.deinit();
        const Case = struct { options: Options, keep: [3]bool };
        for ([_]Case{
            .{ .options = .{ .direction = .forward, .policy = .single }, .keep = .{ false, false, false } },
            .{ .options = .{ .direction = .forward, .policy = .none }, .keep = .{ true, false, true } },
            .{ .options = .{ .direction = .backward, .policy = .single }, .keep = .{ true, true, true } },
            .{ .options = .{ .direction = .backward, .policy = .none }, .keep = .{ true, false, true } },
            .{ .options = .{ .direction = .forward, .policy = .single_class, .include = 1 }, .keep = .{ true, false, true } },
            .{ .options = .{ .direction = .forward, .policy = .single, .include = 1 }, .keep = .{ true, false, false } },
            .{ .options = .{ .direction = .forward, .policy = .none, .steps = 1 }, .keep = .{ false, false, true } },
            .{ .options = .{ .direction = .backward, .policy = .none, .include = 2 }, .keep = .{ true, true, true } },
            .{ .options = .{ .direction = .stepwise, .policy = .none, .start = 3 }, .keep = .{ true, false, true } },
        }) |case| {
            var result = try select(&rows, .least_squares, case.options);
            defer result.deinit();
            try t.expectEqualSlices(bool, &case.keep, result.active);
            try t.expectEqual(16, result.final.rows);
            if (case.options.steps != null) try t.expect(result.reason == .steps);
        }
        try t.expectError(error.InvalidHierarchy, select(&rows, .least_squares, .{ .forced = &.{2} }));
        try t.expectError(error.InvalidEffect, select(&rows, .least_squares, .{ .include = 2, .start = 1 }));
    }
    plan.response = 3;
    plan.trials = 4;
    var rows = try design.Reader.open(&budget, &input, plan);
    defer rows.deinit();
    const method = stream.FittedModel.Method{ .glm = .{ .family = .binomial_logit } };
    for ([_]stream.model_selection.Hierarchy{ .single, .none, .multiple }) |policy| {
        var result = try select(&rows, method, .{ .direction = .forward, .convention = .logistic, .entry = 0.05, .policy = policy });
        defer result.deinit();
        if (policy == .single) {
            try t.expectEqual(0, result.chosen);
            continue;
        }
        try t.expectEqual(1, result.chosen);
        const step = result.steps.items[0];
        try t.expectEqualSlices(usize, if (policy == .multiple) &.{ 0, 1, 2 } else &.{2}, step.effects);
        try t.expectEqual(step.effects.len, step.comparison.df);
        try near(115.2, step.comparison.statistic.?);
        var model = try result.refit(&rows);
        defer model.deinit();
        try near(1.38629436091459, model.fit.beta[model.fit.beta.len - 1]);
    }
    var back = try select(&rows, method, .{ .direction = .backward, .convention = .logistic, .stay = 0.05, .policy = .multiple });
    defer back.deinit();
    try t.expectEqual(0, back.chosen);
    var wald = try select(&rows, method, .{ .direction = .backward, .convention = .logistic, .policy = .multiple, .stop = .none, .steps = 1 });
    defer wald.deinit();
    try near(51.2 * @log(4.0) * @log(4.0), wald.steps.items[0].comparison.statistic.?);
}

fn makeData(correlated: bool) !*Dataset {
    const ds = try Dataset.createOwned(t.allocator, "work.ospart");
    errdefer ds.deinit();
    for ([_][]const u8{ "x", "z", "y", "split", "r" }) |name| _ = try ds.addColumn(name, .num);
    for (levels) |x| for (levels) |z| for (1..7) |i| {
        const r: f64 = @floatFromInt(i);
        const y = if (i == 6) 50 - x else if (i == 5) 10 + 3 * x - 0.5 * z else 10 + 3 * x + z + (2 * r - 5) / 10;
        try ds.appendRow(&.{ num(if (correlated) 3 + 2 * x else x), num(if (correlated) 1 + z + 0.5 * x else z), num(y), num(if (i > 4) r - 4 else 0), num(r) });
    };
    return ds;
}
const spec = design.Plan{ .response = 2, .numeric = &.{ 0, 1 } };
test "engine selection split, block and explicit fold CVPRESS, held-out choice, replay and refit" {
    const ds = try makeData(false);
    defer ds.deinit();
    for (limits, [_]usize{ 1, 17 }) |limit, batch| {
        var budget = Budget{ .parent = t.allocator, .limit = limit };
        defer std.debug.assert(budget.used == 0);
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4 }, .max_batch = batch });
        defer input.deinit();
        var rows = try design.Reader.open(&budget, &input, spec);
        defer rows.deinit();
        var opts = Options{ .partition = split, .direction = .forward, .stop = .none, .choose = .validate };
        var result = try select(&rows, .least_squares, opts);
        defer result.deinit();
        try t.expectEqual(1, result.chosen);
        try t.expectEqual(2, result.steps.items.len);
        try near(9.25, result.initial_measures.validation_loss.?.ase());
        try near(0.25, result.measures().validation_loss.?.ase());
        try near(2.25, result.steps.items[1].measures.validation_loss.?.ase());
        try near(1616, (try result.assess(&rows, .testing)).ase());
        var model = try result.refit(&rows);
        defer model.deinit();
        try t.expectEqual(16, model.fit.rows);
        try near(3, model.fit.beta[1]);
        opts.stop = .validate;
        var stopped = try select(&rows, .least_squares, opts);
        defer stopped.deinit();
        try t.expectEqual(1, stopped.steps.items.len);
        try t.expect(stopped.reason == .no_improvement);
        opts.stop = .none;
        opts.choose = .cv;
        for ([_]stream.partition.Folds{ .{ .split = 4 }, .{ .index = .{ .column = 4, .count = 4 } }, .{ .block = 4 } }) |folds| {
            opts.partition.folds = folds;
            var cv = try select(&rows, .least_squares, opts);
            defer cv.deinit();
            const expected: [3]f64 = if (folds == .block) .{ 285.244444444444, 64.8, 0.8 } else .{ 161.422222222222, 17.4222222222222, 1.42222222222222 };
            try near(expected[0], cv.initial_measures.cv_loss.?.sse);
            try near(expected[1], cv.steps.items[0].measures.cv_loss.?.sse);
            try near(expected[2], cv.measures().cv_loss.?.sse);
            try t.expectEqual(2, cv.chosen);
            try near(1617, (try cv.assess(&rows, .testing)).ase());
        }
    }
}

test "engine selection SAS LASSO and elastic net on shifted correlated predictors and orthogonal data" {
    for ([_]bool{ false, true }) |correlated| {
        var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
        defer std.debug.assert(budget.used == 0);
        const ds = try makeData(correlated);
        defer ds.deinit();
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4 }, .max_batch = 3 });
        defer input.deinit();
        var rows = try design.Reader.open(&budget, &input, spec);
        defer rows.deinit();
        const expected: [4][3]f64 = if (correlated) .{
            .{ 5.67719225705104, 1.16079447755672, 0.84042431027876 },
            .{ 6.38261535135044, 0.93310878592806, 0.81805829086535 },
            .{ 6.9587690282042, 0.89317791022691, 0.36169724111507 },
            .{ 7.54210322314143, 0.60514108872942, 0.6424735106703 },
        } else .{
            .{ 10, 2.74180111025283, 0.74180111025283 },
            .{ 10, 2.19344088820227, 0.59344088820227 },
            .{ 10, 1.96720444101135, 0 },
            .{ 10, 1.37090055512641, 0.37090055512641 },
        };
        for (expected, [_]f64{ 4, 4, 16, 4 }, [_]f64{ 0, 0.25, 0, 1 }) |want, l1, l2| {
            var path = try paths.fit(&rows, .{ .l1 = &.{ 64, l1 }, .l2 = l2, .partition = split });
            defer path.deinit();
            for (want, path.beta) |v, b| try near(v, b);
            try t.expect(path.points[1].kkt < 1e-8);
            try near((try path.assess(&rows, .train)).sse, path.points[1].sse);
        }
        var cv = try paths.fit(&rows, .{ .l1 = &.{ 64, 16, 4, 0 }, .partition = split, .choose = .cv });
        defer cv.deinit();
        try t.expectEqual(3, cv.chosen);
        try near(1.42222222222222, cv.points[3].cv_sse.?);
        try near(0.8, cv.points[3].sse);
        if (!correlated) {
            var valid = try paths.fit(&rows, .{ .l1 = &.{ 64, 16, 4, 0 }, .partition = split, .choose = .validate });
            defer valid.deinit();
            try t.expectEqual(1, valid.chosen);
            try near(1.96720444101135, valid.beta[1]);
            try near(0, valid.beta[2]);
            try near((try valid.assess(&rows, .validate)).ase(), valid.points[1].validation_loss.?.ase());
            var ridge = try paths.fit(&rows, .{ .l1 = &.{0}, .l2 = 1, .partition = split });
            defer ridge.deinit();
            try near(1.5, ridge.beta[1]);
            try near(0.5, ridge.beta[2]);
        }
        const used = budget.used;
        try t.expectError(error.NotConverged, paths.fit(&rows, .{ .l1 = &.{0}, .max_iterations = 0 }));
        try t.expectError(error.InvalidPenalty, paths.fit(&rows, .{ .l1 = &.{ 1, 2 } }));
        try t.expectError(error.InvalidPenalty, paths.fit(&rows, .{ .l1 = &.{std.math.nan(f64)} }));
        try t.expectError(error.InvalidFold, paths.fit(&rows, .{ .l1 = &.{1}, .choose = .cv }));
        try t.expectError(error.InvalidRole, paths.fit(&rows, .{ .l1 = &.{1}, .choose = .validate }));
        try t.expectError(error.InvalidFold, select(&rows, .least_squares, .{ .partition = .{ .folds = .{ .index = .{ .column = 3, .count = 4 } } }, .choose = .cv }));
        try t.expectError(error.InvalidRole, select(&rows, .least_squares, .{ .partition = .{ .roles = .{ .column = 1 } } }));
        try t.expectEqual(used, budget.used);
    }
}

test "engine selection seeded replay, rank loss, and categories absent in training" {
    const ds = try makeData(false);
    defer ds.deinit();
    var reference: [16]usize = undefined;
    for ([_]usize{ 1, 13 }, 0..) |batch, k| {
        var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
        defer std.debug.assert(budget.used == 0);
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3, 4 }, .max_batch = batch });
        defer input.deinit();
        var rows = try design.Reader.open(&budget, &input, spec);
        defer rows.deinit();
        var plan = split;
        plan.folds = .{ .seeded = .{ .count = 3, .seed = 94 } };
        const layout = try plan.prepare(&rows);
        var next: usize = 0;
        for (0..3) |i| {
            var view = rows;
            view.mask = try layout.fold(i, true);
            view.rewind();
            while (try view.nextSparse()) |row| {
                if (k == 0) reference[next] = row.source_number else try t.expectEqual(reference[next], row.source_number);
                next += 1;
            }
        }
        try t.expectEqual(16, next);
        plan.folds = .{ .block = 2 };
        try t.expectError(error.FoldRankLoss, select(&rows, .least_squares, .{ .partition = plan, .choose = .cv, .direction = .backward }));
        const store = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 4 });
        defer store.deinit();
        var cats = try design.Reader.open(&budget, &input, .{ .response = 2, .classes = &.{.{ .store = store, .reference = 5 }} });
        defer cats.deinit();
        try t.expectError(error.MissingTrainingLevel, paths.fit(&cats, .{ .partition = split, .l1 = &.{1}, .choose = .validate }));
        try t.expectError(error.MissingTrainingLevel, select(&cats, .least_squares, .{ .partition = split, .choose = .cv }));
    }
}

fn pathPeak(repeats: usize) !usize {
    var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "work.growth");
    defer ds.deinit();
    for ([_][]const u8{ "x", "z", "y", "fold" }) |name| _ = try ds.addColumn(name, .num);
    {
        var spool = work.Spool{};
        try spool.init(&budget, t.io, 32);
        defer spool.deinit();
        for (0..repeats) |_| for (levels) |x| for (levels) |z| for (levels) |e| {
            const raw = try spool.reserve();
            ct.writeF64(raw, x);
            ct.writeF64(raw[8..], z);
            ct.writeF64(raw[16..], 10 + 3 * x + z + e / 2);
            ct.writeF64(raw[24..], if (e < 0) 1 else 2);
        };
        try spool.install(ds);
    }
    try t.expect(ds.work_file != null);
    budget.peak = budget.used;
    var input = try stream.Reader.open(&budget, .{ .work = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 128 });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, spec);
    defer rows.deinit();
    const part = stream.partition.Plan{ .folds = .{ .index = .{ .column = 3, .count = 2 } } };
    var fit = try select(&rows, .least_squares, .{ .direction = .forward, .partition = part, .criterion = .cv });
    defer fit.deinit();
    try t.expectEqual(2, fit.chosen);
    var path = try paths.fit(&rows, .{ .l1 = &.{ 4, 0 }, .partition = part, .choose = .cv });
    defer path.deinit();
    try t.expectEqual(1, path.chosen);
    try near(3, path.beta[1]);
    try near(1, path.beta[2]);
    try near(@floatFromInt(repeats * 8), path.points[1].cv_sse.?);
    return budget.peak;
}

test "engine selection WORK memory is independent of observation count for fixed width" {
    const small = try pathPeak(256);
    const large = try pathPeak(2048);
    try t.expectEqual(small, large);
    try t.expect(large <= limits[0]);
}

test "engine selection constant column, duplicate columns, zero weights and failed allocation" {
    var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "work.duplicate");
    defer ds.deinit();
    for ([_][]const u8{ "x", "constant", "y", "w" }) |name| _ = try ds.addColumn(name, .num);
    for (levels) |x| try ds.appendRow(&.{ num(x), num(1), num(1 + x), num(1) });
    try ds.appendRow(&.{ num(5), num(999), num(1e300), num(0) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .roles = .{ .weight = 3 } });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 2, .numeric = &.{ 0, 0, 1 } });
    defer rows.deinit();
    const used = budget.used;
    budget.limit = used + 128;
    try t.expectError(error.OutOfMemory, paths.fit(&rows, .{ .l1 = &.{0} }));
    try t.expectEqual(used, budget.used);
    budget.limit = limits[0];
    var path = try paths.fit(&rows, .{ .l1 = &.{ 2, 0 } });
    defer path.deinit();
    try near(1, path.beta[0]);
    try near(0.5, path.beta[1]);
    try near(0.5, path.beta[2]);
    try near(0, path.beta[3]);
    try near(2, path.points[0].sse);
    try near(0, path.points[1].sse);
}

test "engine selection SAS BLOCK puts surplus observations in the first folds" {
    var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "work.osb18uneven");
    defer ds.deinit();
    for ([_][]const u8{ "x", "y" }) |name| _ = try ds.addColumn(name, .num);
    for (1..15) |i| try ds.appendRow(&.{ num(@floatFromInt(i)), num(@floatFromInt(2 * i + i * i % 7)) });
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 }, .max_batch = 3 });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0} });
    defer rows.deinit();
    var result = try select(&rows, .least_squares, .{ .partition = .{ .folds = .{ .block = 4 } }, .direction = .forward, .stop = .none, .choose = .cv });
    defer result.deinit();
    try near(1542.32099173553, result.initial_measures.cv_loss.?.sse);
    try near(30.9099346751721, result.measures().cv_loss.?.sse);
}

test "engine selection SAS SINGLECLASS requires both parents of a mixed interaction" {
    var budget = Budget{ .parent = t.allocator, .limit = limits[0] };
    defer std.debug.assert(budget.used == 0);
    const ds = try Dataset.createOwned(t.allocator, "work.osb17mix");
    defer ds.deinit();
    for ([_][]const u8{ "x", "z", "y" }) |name| _ = try ds.addColumn(name, .num);
    for (levels) |x| for (levels) |z| for ([_]f64{ -0.3, -0.1, 0.1, 0.3 }) |e| {
        try ds.appendRow(&.{ num(x), num(z), num(10 + 0.15 * x + 0.02 * z + 3 * x * z + e) });
    };
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 }, .max_batch = 3 });
    defer input.deinit();
    const store = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
    defer store.deinit();
    const effects = [_]design.Effect{.{ .store = store, .reference = 0 }};
    var rows = try design.Reader.open(&budget, &input, .{ .response = 2, .numeric = &.{0}, .classes = &effects, .interactions = &.{.{ .numeric = &.{0}, .classes = &effects }} });
    defer rows.deinit();
    for ([_]Options{
        .{ .direction = .forward, .policy = .single_class, .include = 1 },
        .{ .direction = .forward, .policy = .single_class, .forced = &.{1} },
        .{ .direction = .forward, .policy = .single_class, .include = 2 },
        .{ .direction = .forward, .policy = .none, .include = 1 },
    }, [_]bool{ false, false, true, true }) |opts, expected| {
        var result = try select(&rows, .least_squares, opts);
        defer result.deinit();
        try t.expectEqual(expected, result.active[2]);
    }
}
