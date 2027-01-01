//! Test-only adapter for scripts/test_stat_cases.py. Keep the reference
//! calculations in Python and read the generated input via real WORK storage.
const std = @import("std");
const sas = @import("sas");
const stats = sas.stat_stream;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3 or args.len > 5) return error.BadArguments;
    const kib = try std.fmt.parseInt(usize, args[1], 10);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], init.arena.allocator(), .limited(1024 * 1024));
    var budget = sas.engine.Budget{ .parent = init.gpa, .limit = kib * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sas.dataset.Dataset.createOwned(init.gpa, "work.cases");
    defer ds.deinit();
    for ([_][]const u8{ "g", "class", "x", "y", "f", "w" }) |col| _ = try ds.addColumn(col, .num);
    {
        var spool = sas.engine.work.Spool{};
        try spool.init(&budget, init.io, 48);
        defer spool.deinit();
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            const raw = try spool.reserve();
            for (0..6) |i| {
                const field = fields.next() orelse return error.MissingField;
                const value = if (std.mem.eql(u8, field, ".")) sas.Value.missing.num else try std.fmt.parseFloat(f64, field);
                sas.engine.column_table.writeF64(raw[8 * i ..], value);
            }
            if (fields.next() != null) return error.ExtraField;
        }
        try spool.install(ds);
        if (ds.rowCount() * 48 > budget.limit / 8 and ds.work_file == null) return error.ExpectedDisk;
    }

    // An extra test pass reads a small generated fixture from a native
    // file. Only the test producer needs the resident copy.
    var native: ?sas.sas7bdat.StreamReader = null;
    defer if (native) |*input| input.deinit();
    if (args.len == 4) {
        if (ds.work_file != null) return error.ExpectedResidentFixture;
        const bytes_out = try sas.sas7bdat.write(init.arena.allocator(), ds);
        {
            const file = try std.Io.Dir.cwd().createFile(init.io, args[3], .{ .exclusive = true });
            defer file.close(init.io);
            try file.writeStreamingAll(init.io, bytes_out);
        }
        native = try sas.sas7bdat.StreamReader.open(budget.allocator(), init.io, args[3], ds.name);
    }
    const source: sas.engine.batch.Source = if (native) |*input| .{ .native = input } else if (ds.work_file != null) .{ .work = ds } else .{ .memory = ds };
    const scoring_bands = args.len == 5 and std.mem.startsWith(u8, args[3], "load_bands");
    var reader = try stats.Reader.open(&budget, source, if (scoring_bands) .{
        .columns = &.{ 2, 0 },
    } else .{
        .columns = &.{ 0, 1, 2, 3, 4, 5 },
        .roles = .{ .by = &.{0}, .analysis = &.{ 2, 3 }, .frequency = 4, .weight = 5 },
    });
    defer reader.deinit();
    if (args.len == 5) return extended(init.io, &budget, &reader, args[3], args[4]);
    const policy = stats.selection.Policy{ .missing_columns = &.{ 2, 3 }, .frequency = .truncate_positive, .weight = .positive_only };
    var dict = try stats.ClassStore.build(&budget, init.io, &reader, .{
        .column = 1,
        .policy = policy,
        .membership = .{ .missing = .include },
        .ordering = .data,
    });
    defer dict.deinit();
    var by = try stats.groups.Cursor.init(budget.allocator(), &reader.descriptor, reader.roles.by, &.{}, true);
    defer by.deinit();
    var d = sas.diag.Diagnostics.init(init.arena.allocator());
    var buf: [4096]u8 = undefined;
    var writer = std.Io.File.Writer.initStreaming(.stdout(), init.io, &buf);
    const out = &writer.interface;
    while (try reader.nextSelected(policy)) |obs| {
        _ = try by.push(obs.cells, &d);
        const level = try dict.lookup(obs.cells[1]) orelse return error.MissingLevel;
        try out.print("{d} {d} {d} {d:.0} {d:.0} {d:.0}\n", .{
            obs.source_number, by.number, level, obs.frequency.num, obs.weight.num, (try dict.level(level)).frequency,
        });
    }
    try out.flush();
}

const Summary = struct {
    out: *std.Io.Writer,
    pub fn emit(self: *Summary, rank: usize, m: stats.aggregate.Moments) !void {
        try self.out.print("M {d} {d} {d} {d} {d} {d}\n", .{ rank, m.valid.n, m.nmiss, m.valid.sumw, m.mean, m.css });
    }
};

const Distribution = struct {
    out: *std.Io.Writer,
    pub fn emit(self: *Distribution, rank: usize, x: f64, c: stats.aggregate.Counts) !void {
        try self.out.print("D {d} {d} {d} {d}\n", .{ rank, x, c.n, c.sumw });
    }
};

fn extended(io: std.Io, budget: *sas.engine.Budget, reader: *stats.Reader, mode: []const u8, name: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var writer = std.Io.File.Writer.initStreaming(.stdout(), io, &buf);
    const out = &writer.interface;
    if (std.mem.eql(u8, mode, "path")) {
        const levels = try stats.ClassStore.build(budget, io, reader, .{ .column = 1 });
        defer levels.deinit();
        const spec = if (std.mem.eql(u8, name, "numeric"))
            stats.design.Plan{ .response = 3, .numeric = &.{ 2, 1 } }
        else
            stats.design.Plan{ .response = 3, .numeric = &.{2}, .classes = &.{.{ .store = levels, .reference = 0 }} };
        var rows = try stats.design.Reader.open(budget, reader, spec);
        defer rows.deinit();
        const split = stats.partition.Plan{ .roles = .{ .column = 0 }, .folds = .{ .split = 3 } };
        var path = try stats.regularization.fit(&rows, .{
            .l1 = &.{ 4000, 250, 40, 0 },
            .l2 = 0.25,
            .partition = split,
            .choose = .cv,
            .tolerance = 1e-13,
        });
        defer path.deinit();
        for (path.points) |point| try out.print("R {d} {d} {d}\n", .{ point.l1, point.sse, point.cv_sse.? });
        try out.print("B {d} {d} {d} {d} {d} {d}\n", .{
            path.chosen,                               path.beta[0],                             path.beta[1], path.beta[2],
            (try path.assess(&rows, .validate)).ase(), (try path.assess(&rows, .testing)).ase(),
        });
        var choice = try stats.model_selection.select(&rows, .least_squares, .{
            .partition = split,
            .direction = .forward,
            .choose = .cv,
            .stop = .none,
            .criterion = .validate,
        });
        defer choice.deinit();
        for (choice.steps.items) |step|
            try out.print("F {d} {d} {d}\n", .{ step.index, step.measures.validation_loss.?.ase(), step.measures.cv_loss.?.sse });
        return out.flush();
    }
    if (std.mem.eql(u8, mode, "selection")) {
        var rows = try stats.design.Reader.open(budget, reader, .{ .response = 3, .numeric = &.{ 0, 1, 2 } });
        defer rows.deinit();
        var opts = stats.model_selection.Options{ .entry = 0.05, .stay = 0.10 };
        opts.direction = std.meta.stringToEnum(@TypeOf(opts.direction), name) orelse return error.BadArguments;
        var path = try stats.model_selection.select(&rows, .least_squares, opts);
        defer path.deinit();
        for (path.steps.items) |step| {
            try out.print("S {d} {d} {d}\n", .{ step.index, @intFromBool(step.entered), step.comparison.statistic.? });
        }
        var selected = try path.refit(&rows);
        defer selected.deinit();
        try out.print("A {d} {d} {d} {d}\n", .{
            @intFromBool(path.active[0]), @intFromBool(path.active[1]), @intFromBool(path.active[2]), selected.fit.rows,
        });
        return out.flush();
    }
    if (std.mem.eql(u8, mode, "effects")) {
        const first = try stats.ClassStore.build(budget, io, reader, .{ .column = 0 });
        defer first.deinit();
        const second = try stats.ClassStore.build(budget, io, reader, .{ .column = 1 });
        defer second.deinit();
        if (std.mem.eql(u8, name, "three")) {
            const third = try stats.ClassStore.build(budget, io, reader, .{ .column = 2 });
            defer third.deinit();
            const abc = [_]stats.design.Effect{
                .{ .store = first, .reference = 1 },
                .{ .store = second, .reference = 0 },
                .{ .store = third, .reference = 1 },
            };
            var rows = try stats.design.Reader.open(budget, reader, .{
                .response = 3,
                .classes = &abc,
                .interactions = &.{
                    .{ .classes = abc[0..2] },
                    .{ .classes = &.{ abc[0], abc[2] } },
                    .{ .classes = abc[1..] },
                    .{ .classes = &abc },
                },
            });
            defer rows.deinit();
            const live = budget.used;
            budget.peak = live;
            var fit = try stats.design.leastSquaresWithOptions(&rows, .{ .covariance = true });
            defer fit.deinit();
            for ([_]usize{ 0, 3 }) |i| {
                const result = try stats.effects.testEffect(&rows, &fit, .type_iv, i);
                try out.print("V {d} {d} {d}\n", .{ i, result.df, result.ss.? });
            }
            try out.print("P {d}\n", .{budget.peak - live});
            return out.flush();
        }
        const classes = [_]stats.design.Effect{ .{ .store = first, .reference = 1 }, .{ .store = second, .reference = 0 } };
        var rows = try stats.design.Reader.open(budget, reader, .{ .response = 3, .classes = &classes, .interactions = &.{.{ .classes = &classes }} });
        defer rows.deinit();
        const live = budget.used;
        budget.peak = live;
        var fit = try stats.design.leastSquaresWithOptions(&rows, .{ .covariance = true });
        defer fit.deinit();
        if (std.mem.eql(u8, name, "type_iv")) {
            for (0..2) |i| {
                const result = try stats.effects.testEffect(&rows, &fit, .type_iv, i);
                try out.print("V {d} {d} {d}\n", .{ i, result.df, result.ss.? });
            }
            try out.print("P {d}\n", .{budget.peak - live});
            return out.flush();
        }
        if (std.mem.eql(u8, name, "gaps")) {
            for (0..3) |i| {
                const test_value = try stats.effects.testEffect(&rows, &fit, .type_iii, i);
                try out.print("G {d} {d} {d}\n", .{ i, test_value.df, test_value.ss.? });
            }
            var table = try stats.margins.Margins.init(&rows, &fit, null, 0.05);
            defer table.deinit();
            var cells: [12][2]stats.margins.Level = undefined;
            var levels: [12][]const stats.margins.Level = undefined;
            for (&cells, &levels, 0..) |*pair, *level, i| {
                pair.* = .{ .{ .column = 0, .rank = i / 3 }, .{ .column = 1, .rank = i % 3 } };
                level.* = pair;
            }
            var family = try stats.adjustments.Family.init(&table, &levels, .{ .method = .scheffe });
            defer family.deinit();
            try out.print("L {d} {d} {d}\n", .{ family.participating, family.count, family.rank });
            var sidak = try stats.adjustments.Family.init(&table, &levels, .{ .method = .sidak });
            defer sidak.deinit();
            for (0..levels.len) |i| {
                for (i + 1..levels.len) |j| {
                    const diff = sidak.difference(i, j) catch |err| switch (err) {
                        error.NonEstimable => continue,
                        else => return err,
                    };
                    try out.print("D {d} {d} {d}\n", .{ diff.raw.estimate, diff.raw.p_value.?, diff.adjusted_p.? });
                }
            }
            try out.print("P {d}\n", .{budget.peak - live});
            return out.flush();
        }
        for ([_]stats.effects.Kind{ .type_i, .type_ii, .type_iii }, 1..) |kind, number| {
            for (0..3) |i| {
                const test_value = try stats.effects.testEffect(&rows, &fit, kind, i);
                try out.print("T {d} {d} {d} {d}\n", .{ number, i, test_value.ss.?, test_value.statistic.? });
            }
        }
        var table = try stats.margins.Margins.init(&rows, &fit, null, 0.05);
        defer table.deinit();
        for (0..2) |rank| {
            const m = try table.mean(&.{.{ .column = 0, .rank = rank }});
            try out.print("M {d} {d} {d}\n", .{ rank, m.mean, m.se_mean });
        }
        try out.print("P {d}\n", .{budget.peak - live});
        return out.flush();
    }
    if (std.mem.eql(u8, mode, "save_bands")) {
        // Two labels merge four observed raw values. Scoring will include
        // values absent at training time but covered by the stored ranges.
        sas.format.setUserFormats(&.{.{ .name = "osband", .is_char = false, .entries = &.{
            .{ .lo = 1, .hi = 3, .hi_excl = true, .label = "A" },
            .{ .lo = 3, .hi = 5, .hi_excl = true, .label = "B" },
            .{ .is_other = true, .label = "C" },
        } }});
        defer sas.format.clearUserFormats();
        reader.descriptor.columns.items[0].format = "osband.";
        budget.peak = budget.used;
        const store = try stats.ClassStore.build(budget, io, reader, .{ .column = 0 });
        defer store.deinit();
        var model = try stats.FittedModel.train(budget, reader, .{
            .response = 3,
            .numeric = &.{2},
            .classes = &.{.{ .store = store, .reference = 0 }},
        }, .least_squares);
        defer model.deinit();
        try model.save(io, .cwd(), name, .{});
        try out.print("P {d} {d}\n", .{ model.fit.rows, budget.peak });
        return out.flush();
    }
    if (std.mem.startsWith(u8, mode, "load_bands")) {
        if (std.mem.eql(u8, mode, "load_bands_conflict")) {
            sas.format.setUserFormats(&.{.{ .name = "osband", .is_char = false, .entries = &.{
                .{ .lo = 1, .hi = 3, .hi_excl = true, .label = "B" },
                .{ .lo = 3, .hi = 5, .hi_excl = true, .label = "A" },
            } }});
        }
        defer sas.format.clearUserFormats();
        var model = try stats.FittedModel.restore(budget, io, .cwd(), name);
        defer model.deinit();
        var scorer = try model.bind(reader, 0.05);
        defer scorer.deinit();
        while (try scorer.next()) |r|
            try out.print("S {d} {d}\n", .{ r.source_number, if (r.prediction) |p| p.mean else std.math.nan(f64) });
        for ([_]?[]const stats.margins.Setting{ null, &.{} }) |at| {
            var table = try stats.margins.Margins.stored(&model, at, 0.05);
            defer table.deinit();
            for (0..2) |rank| {
                const m = try table.mean(&.{.{ .column = 0, .rank = rank }});
                try out.print("M {d} {d}\n", .{ rank, m.mean });
            }
        }
        return out.flush();
    }
    if (std.mem.eql(u8, mode, "save_model")) {
        var model = try stats.FittedModel.train(budget, reader, .{ .response = 3, .numeric = &.{2}, .trials = 0 }, .{
            .glm = .{ .family = .binomial_logit, .information = .observed },
        });
        defer model.deinit();
        return model.save(io, .cwd(), name, .{});
    }
    if (std.mem.eql(u8, mode, "score_model")) {
        var model = try stats.FittedModel.restore(budget, io, .cwd(), name);
        defer model.deinit();
        var scorer = try model.bind(reader, 0.05);
        defer scorer.deinit();
        while (try scorer.next()) |r| {
            try out.print("S {d} {d}\n", .{ r.source_number, if (r.prediction) |pred| pred.mean else std.math.nan(f64) });
        }
        const c = try model.fit.criteria(.logistic);
        try out.print("L {d} {d}\n", .{ c.aic, c.bic });
        return out.flush();
    }
    if (std.mem.eql(u8, mode, "influence")) {
        var rows = try stats.design.Reader.open(budget, reader, .{ .response = 3, .numeric = &.{2} });
        defer rows.deinit();
        var fit = try stats.design.leastSquaresWithOptions(&rows, .{ .covariance = true });
        defer fit.deinit();
        var pass = try fit.diagnostics(&rows, .reg);
        defer pass.deinit();
        var changes: [2]f64 = undefined;
        while (try pass.next(&changes)) |d| {
            try out.print("I {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
                d.source_number, d.leverage, d.press_residual.?, d.standardized_pearson.?, d.rstudent.?,
                d.cookd.?,       d.dffits.?, d.covratio.?,       changes[0],               changes[1],
            });
        }
        const summary = try pass.summary();
        try out.print("T {d} {d} {d} {d} {d}\n", .{ summary.leverage_sum, summary.press.?, summary.root_mse.?, summary.r_square.?, summary.adjusted_r_square.? });
        return out.flush();
    }
    if (std.mem.eql(u8, mode, "inference")) {
        const firth = std.mem.eql(u8, name, "firth");
        var rows = try stats.design.Reader.open(budget, reader, .{
            .response = 3,
            .numeric = &.{2},
            .trials = if (firth) 0 else null,
        });
        defer rows.deinit();
        var fit = try stats.glm.fit(&rows, .{
            .family = if (firth) .binomial_logit else .poisson_log,
            .firth = firth,
            .covariance = true,
        });
        defer fit.deinit();
        if (firth) {
            try out.print("F {d} {d} {d}\n", .{ fit.beta[0], fit.beta[1], fit.se[1] });
        } else {
            const ci = try stats.profile.interval(&rows, &fit, .{ .coefficient = 1 }, .{ .tolerance = 1e-10 });
            try out.print("P {d} {d} {d}\n", .{ ci.estimate, ci.lower, ci.upper });
            for ([_]?usize{ null, 1 }) |subject| {
                var v: [1]f64 = undefined;
                _ = try stats.robust.covariance(&rows, &fit, io, subject, &.{ 0, 1 }, &v);
                try out.print("V {d}\n", .{v[0]});
            }
        }
        if (rows.x.len != 0) return error.UnexpectedDenseRow;
        return out.flush();
    }
    if (std.mem.eql(u8, mode, "glm")) {
        try glmCases(io, budget, reader, out, name);
        return out.flush();
    }
    if (std.mem.eql(u8, mode, "fit")) {
        const full = std.mem.eql(u8, name, "aliases");
        const with_class = full or std.mem.eql(u8, name, "class");
        const levels = if (with_class) try stats.ClassStore.build(budget, io, reader, .{
            .column = 1,
            .ordering = .internal,
            .policy = .{ .missing_columns = &.{ 2, 3 }, .frequency = .truncate_positive, .weight = .positive_only },
        }) else null;
        defer if (levels) |store| store.deinit();
        const effect = if (levels) |store| [_]stats.design.Effect{.{ .store = store, .reference = if (full) null else 0 }} else undefined;
        var rows = try stats.design.Reader.open(budget, reader, .{
            .response = 3,
            .numeric = if (full) &.{ 2, 2 } else &.{2},
            .classes = if (with_class) &effect else &.{},
        });
        defer rows.deinit();
        for ([_]bool{ false, true }) |log_link| {
            var fit = if (log_link) try stats.design.poissonLog(&rows, 100) else try stats.design.leastSquares(&rows);
            defer fit.deinit();
            if (full) {
                try out.print("X {d}", .{fit.rank});
                for (fit.aliased) |alias| try out.print(" {d}", .{@intFromBool(alias)});
                try out.writeByte('\n');
                continue;
            }
            const loss = switch (fit.criterion) {
                inline else => |x| x,
            };
            try out.print("{s} {d} {d} {d} {d}", .{ if (log_link) "P" else "R", fit.rows, fit.n, fit.rank, loss });
            for (fit.beta) |b| try out.print(" {d}", .{b});
            for (fit.se) |se| try out.print(" {d}", .{se});
            try out.writeByte('\n');
        }
        try out.print("B {d}\n", .{budget.peak});
        return out.flush();
    }
    const shell = std.mem.eql(u8, name, "shell");
    const ordering = if (shell) stats.classes.Order.freq else std.meta.stringToEnum(stats.classes.Order, name) orelse return error.BadArguments;
    var store = try stats.ClassStore.build(budget, io, reader, .{
        .column = 1,
        .ordering = ordering,
        .ties = if (shell) .shell_formatted else .internal,
        .policy = .{ .frequency = .truncate_positive, .weight = .positive_only },
    });
    defer store.deinit();
    try out.print("C {d} {d}\n", .{ store.count, store.diskBytes() });
    for (0..store.count) |rank| {
        const item = try store.level(rank);
        try out.print("L {d} {d} {d}\n", .{ item.value.num, item.first_row, item.frequency });
        if ((try store.lookup(item.value)) != rank) return error.BadRank;
    }
    if ((try store.lookup(.{ .num = 1e20 })) != null) return error.BadRank;
    if (std.mem.eql(u8, mode, "summaries")) {
        var m = Summary{ .out = out };
        var d = Distribution{ .out = out };
        const a = try stats.aggregate.summarize(reader, store, 2, &m);
        const b = try stats.aggregate.distribution(reader, store, 2, &d);
        try out.print("A {d} {d} {d}\n", .{ a.spill_write, b.spill_write, budget.peak });
    }
    try out.flush();
}

/// The first field holds trials in grouped logistic tests. Other fixtures
/// use binary outcomes or a positive continuous response.
fn glmCases(io: std.Io, budget: *sas.engine.Budget, input: *stats.Reader, out: *std.Io.Writer, request: []const u8) !void {
    const observed = std.mem.startsWith(u8, request, "observed_");
    const name = if (observed) request["observed_".len..] else request;
    const scoring = std.mem.eql(u8, name, "wide_cov");
    const wide = scoring or std.mem.eql(u8, name, "wide");
    const cross = std.mem.eql(u8, name, "cross");
    const binary = std.mem.eql(u8, name, "binary");
    const joint = std.mem.eql(u8, name, "nb_ml");
    const family: stats.glm.Family = if (wide or cross or binary)
        .binomial_logit
    else if (std.mem.eql(u8, name, "gamma"))
        .gamma_log
    else if (std.mem.eql(u8, name, "inverse"))
        .inverse_gaussian_log
    else if (std.mem.eql(u8, name, "reciprocal"))
        .gamma_inverse
    else if (std.mem.eql(u8, name, "identity"))
        .poisson_identity
    else if (std.mem.eql(u8, name, "normal_log"))
        .gaussian_log
    else if (joint or std.mem.eql(u8, name, "nb"))
        .{ .negative_binomial_log = 0.5 }
    else
        return error.BadArguments;
    const levels = if (wide or cross) try stats.ClassStore.build(budget, io, input, .{
        .column = 1,
        .ordering = .internal,
        .policy = .{ .frequency = .truncate_positive, .weight = .positive_only, .missing_columns = &.{ 0, 2, 3 } },
    }) else null;
    defer if (levels) |s| s.deinit();
    const effects = if (levels) |s| [_]stats.design.Effect{.{ .store = s, .reference = 0 }} else undefined;
    const interaction = [_]stats.design.Interaction{.{ .numeric = &.{2}, .classes = &effects }};
    var reader = try stats.design.Reader.open(budget, input, .{
        .response = 3,
        .trials = if (cross or wide) 0 else null,
        .offset = if (joint) .{ .exposure = 1 } else null,
        .numeric = if (wide) &.{} else &.{2},
        .classes = if (levels != null) &effects else &.{},
        .interactions = if (cross) &interaction else &.{},
    });
    defer reader.deinit();
    // Measure live fit allocations independently of the initial sort.
    const discovery_peak = budget.peak;
    budget.peak = budget.used;
    var fit = try stats.glm.fit(&reader, .{
        .family = family,
        .covariance = scoring or cross or observed,
        .dispersion = if (joint) .maximum_likelihood else .unit,
        .information = if (observed) .observed else .expected,
    });
    defer fit.deinit();
    if (reader.x.len != 0) return error.UnexpectedDenseRow;
    try out.print("G {d} {d} {d} {d} {d} {d}\n", .{ fit.rows, fit.n, fit.rank, fit.trials orelse 0, fit.deviance.?, fit.criterion.pearson });
    for (fit.beta, fit.se, 0..) |b, se, i| try out.print("V {d} {d} {d}\n", .{ i, b, se });
    if (observed) {
        const ic = try fit.criteria(.genmod);
        var inf = try fit.inference(0.05);
        defer inf.deinit();
        if (joint) {
            const alpha = try fit.negativeBinomialAlpha(0.05);
            try out.print("A {d} {d} {d} {d}\n", .{ alpha.estimate, alpha.se, try inf.alphaCovariance(0), try inf.alphaCovariance(1) });
        }
        try out.print("O {d} {d} {d} {d} {d} {d}\n", .{
            fit.likelihood.?.full,    ic.aic,                   ic.bic,
            try inf.covariance(0, 0), try inf.covariance(0, 1), try inf.covariance(1, 1),
        });
        return;
    }
    if (scoring or cross) {
        var model = try fit.inference(0.05);
        defer model.deinit();
        if (scoring) {
            // Two different CLASS levels have no edge in the information
            // pattern, yet both coefficients share the reference variance.
            try out.print("C {d}\n", .{try model.covariance(1, reader.width - 1)});
            const score = try model.predictSparse(&.{ .{ .column = 0, .value = 1 }, .{ .column = reader.width - 1, .value = 1 } });
            try out.print("P {d} {d} {d} {d}\n", .{ score.mean, score.se_eta, score.lower, score.upper });
        } else {
            // Intercept, numeric predictor, CLASS level, interaction.
            const test_result = try model.joint(&.{ 0, 0, 1, 0, 0, 0, 0, 1 }, &.{ 0, 0 });
            try out.print("W {d} {d}\n", .{ test_result.statistic, test_result.p_value });
            reader.rewind();
            while (try reader.nextScore()) |row| {
                const score = try model.predictSparse(row.entries orelse return error.MissingLevel);
                try out.print("P {d} {d} {d}\n", .{ row.source_number, score.mean, score.se_eta });
            }
        }
    }
    if (scoring) {
        var pass = try fit.diagnostics(&reader, .logistic);
        defer pass.deinit();
        const live = budget.used;
        var saturated: usize = 0;
        var max_error: f64 = 0;
        while (try pass.next(null)) |d| {
            if (d.c == null) saturated += 1;
            max_error = @max(max_error, @abs(d.leverage - @as(f64, @floatFromInt(fit.rank)) / fit.n));
        }
        if (budget.used != live or reader.x.len != 0) return error.UnexpectedDenseRow;
        const totals = try pass.summary();
        try out.print("D {d} {d} {d} {d} {d}\n", .{ saturated, max_error, totals.leverage_sum, totals.pearson, totals.deviance });
    }
    try out.print("B {d} {d} {d} {d}\n", .{ budget.peak, discovery_peak, fit.information_entries, if (levels) |s| s.diskBytes() else 0 });
}
