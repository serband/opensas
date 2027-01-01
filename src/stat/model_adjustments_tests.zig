const std = @import("std");
const t = std.testing;
const stream = @import("stream.zig");
const design = stream.design;
const Budget = @import("../engine/budget.zig").Budget;
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;

fn num(x: usize) Value {
    return .{ .num = @floatFromInt(x) };
}

fn sample(names: []const []const u8) !*Dataset {
    const ds = try Dataset.createOwned(t.allocator, "input");
    errdefer ds.deinit();
    for (names) |name| _ = try ds.addColumn(name, .num);
    return ds;
}

fn generate(id: usize) !*Dataset {
    const ds = try sample(&.{ "a", "b", "c", "y" });
    errdefer ds.deinit();
    for (1..4) |a| {
        for (1..4) |b| {
            for (1..3) |c| {
                const omit = switch (id) {
                    1 => a == b,
                    2 => (a == 3) != (b == 3),
                    3, 4 => a * b * c == 2 or (a == 3 and b == 1),
                    5 => (a == 1 and b == 1) or (a == 2 and b == 3),
                    else => unreachable,
                };
                if (omit) continue;
                for (1..3 + (a + b + c) % 3) |r| {
                    const y = 3 * a + 2 * b + c + a * b * c + (7 * a + 11 * b + 3 * c + r) % 5;
                    try ds.appendRow(&.{ num(a), num(b), num(c), num(y) });
                }
            }
        }
    }
    return ds;
}

// SAS OnDemand 9.4 M9, stream_adjustments.sas. The three-factor
// table is fitted both with and without the highest interaction.
test "model effects SAS diagonal, disconnected, asymmetric and three-way gaps" {
    try check(1, &.{ 2, 2, 1 }, &.{ 641.924866404635, 450.027696531367, 0.5696484201157 });
    try check(2, &.{ 1, 1, 1 }, &.{ 141.407334028501, 109.757698992005, 0.07678136948209 });
    try check(5, &.{ 2, 2, 2 }, &.{ 1279.33726290145, 670.789722891524, 75.0139451936798 });
    try check(3, &.{ 2, 2, 1, 2, 2, 1, 1 }, &.{ 963.24827024827, 376.088176347207, 266.49117440225, 21.3658065648585, 15.1579778830963, 7.787037037037, 6.75 });
    try check(4, &.{ 2, 2, 1, 2, 2, 1 }, &.{ 727.5625, 380.298342364786, 201.667925478348, 23.7528715285971, 17.0182125717881, 8.64009287925692 });
}

fn check(id: usize, dfs: []const usize, ss: []const f64) !void {
    var budget = Budget{ .parent = t.allocator, .limit = 256 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try generate(id);
    defer ds.deinit();
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 2 });
    defer input.deinit();
    const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
    defer b.deinit();
    const c = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 2 });
    defer c.deinit();
    for ([_]?usize{ null, 0, 1, 2 }) |ref| {
        const classes = [_]design.Effect{ .{ .store = a, .reference = ref }, .{ .store = b, .reference = ref }, .{ .store = c, .reference = if (ref) |r| r % 2 else null } };
        const interactions = [_]design.Interaction{
            .{ .classes = &.{ classes[1], classes[0] } }, .{ .classes = &.{ classes[2], classes[0] } }, .{ .classes = classes[1..] }, .{ .classes = &classes },
        };
        const n: usize = if (ss.len == 3) 2 else 3;
        var rows = try design.Reader.open(&budget, &input, .{ .response = 3, .classes = classes[0..n], .interactions = interactions[0 .. ss.len - n] });
        defer rows.deinit();
        var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
        defer fit.deinit();
        for (ss, dfs, 0..) |expected, df, i| {
            errdefer std.debug.print("design {d}, reference {?d}, term {d}\n", .{ id, ref, i });
            const result = try stream.effects.testEffect(&rows, &fit, .type_iii, i);
            try t.expectEqual(df, result.df);
            try t.expectApproxEqAbs(expected, result.ss.?, 1e-8);
            if (id == 3 and i == 0) try t.expectError(error.UnsupportedTypeIV, stream.effects.testEffect(&rows, &fit, .type_iv, i));
        }
    }
}

test "model effects SAS GLM NOINT and implicitly nested cells" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try generate(1);
    defer ds.deinit();
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 2 });
    defer input.deinit();
    const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
    defer b.deinit();
    const classes = [_]design.Effect{ .{ .store = a }, .{ .store = b } };
    {
        var reduced = try design.Reader.open(&budget, &input, .{ .response = 3, .intercept = false, .classes = &.{.{ .store = a, .reference = 1 }} });
        defer reduced.deinit();
        var fit = try design.leastSquaresWithOptions(&reduced, .{ .covariance = true });
        defer fit.deinit();
        try t.expectError(error.NonEstimable, stream.effects.testEffect(&reduced, &fit, .type_iii, 0));
    }
    for ([_]struct { main: usize, cross: bool, df: []const usize, ss: []const f64 }{
        .{ .main = 2, .cross = true, .df = &.{ 2, 2, 1 }, .ss = &.{ 641.924866404635, 450.027696531367, 0.5696484201157 } },
        .{ .main = 0, .cross = true, .df = &.{6}, .ss = &.{13010.4476190476} },
        .{ .main = 1, .cross = false, .df = &.{3}, .ss = &.{12559.4819347319} },
        .{ .main = 1, .cross = true, .df = &.{ 3, 3 }, .ss = &.{ 12947.3479686979, 450.965684315684 } },
    }) |case| {
        var rows = try design.Reader.open(&budget, &input, .{ .response = 3, .intercept = false, .classes = classes[0..case.main], .interactions = if (case.cross) &.{.{ .classes = &classes }} else &.{} });
        defer rows.deinit();
        var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
        defer fit.deinit();
        for (case.ss, case.df, 0..) |expected, df, i| {
            const result = try stream.effects.testEffect(&rows, &fit, .type_iii, i);
            try t.expectEqual(df, result.df);
            try t.expectApproxEqAbs(expected, result.ss.?, 1e-8);
        }
    }
}

const Family = stream.adjustments.Family;
const Method = stream.adjustments.Method;
const Margins = stream.margins.Margins;
const Level = stream.margins.Level;

test "model adjustments SAS MIXED unequal group sizes and shared control" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "g", "y" });
    defer ds.deinit();
    for (1..5) |g| {
        for (1..3 + g) |i| try ds.appendRow(&.{ num(g), num(g + (3 * i + g) % 7) });
    }
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 }, .max_batch = 2 });
    defer input.deinit();
    const g = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer g.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .classes = &.{.{ .store = g, .reference = 3 }} });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    var table = try Margins.init(&rows, &fit, null, 0.05);
    defer table.deinit();
    const levels = [_][]const Level{
        &.{.{ .column = 0, .rank = 0 }}, &.{.{ .column = 0, .rank = 1 }}, &.{.{ .column = 0, .rank = 2 }}, &.{.{ .column = 0, .rank = 3 }},
    };
    const cases = [_]struct { method: Method, p: [6]f64, lower: f64 }{
        .{ .method = .bon, .p = .{ 1, 0.38837247782393, 0.26144096616966, 1, 0.76511382141671, 1 }, .lower = -8.3417573632385 },
        .{ .method = .sidak, .p = .{ 0.98524896009042, 0.3306927690448, 0.23456270336685, 0.70129614288764, 0.55890111744873, 0.99999404281972 }, .lower = -8.32485413833 },
        .{ .method = .scheffe, .p = .{ 0.92392593694754, 0.30145387886015, 0.22516105454704, 0.59236414894178, 0.4775054295115, 0.99857377060317 }, .lower = -8.4971674926712 },
        .{ .method = .tukey, .p = .{ 0.90124711522507, 0.23251943768066, 0.16604179269704, 0.51781816636179, 0.39949961917307, 0.9980791123171 }, .lower = -8.0856693391624 },
        .{ .method = .smm, .p = .{ 0.97899906186345, 0.30215297954529, 0.21434579102759, 0.65836084071265, 0.51692218706882, 0.9999903594546 }, .lower = -8.2683475780561 },
    };
    for (cases) |case| {
        errdefer std.debug.print("method {s}\n", .{@tagName(case.method)});
        var family = try Family.init(&table, &levels, .{ .method = case.method });
        defer family.deinit();
        try t.expectEqual(6, family.count);
        if (case.method == .scheffe) try t.expectEqual(3, family.rank);
        // R qtukey(.95,4,14)/sqrt(2) and independent integration
        // over chi-square(14) of (2*Phi(t*s)-1)^6.
        if (case.method == .tukey) try t.expectApproxEqAbs(@as(f64, 2.9065669142447), family.critical, 1e-8);
        if (case.method == .smm) try t.expectApproxEqAbs(@as(f64, 3.022250905716926), family.critical, 1e-9);
        var k: usize = 0;
        for (0..4) |i| {
            for (i + 1..4) |j| {
                const d = try family.difference(i, j);
                try t.expectApproxEqAbs(case.p[k], d.adjusted_p.?, 1e-10);
                if (i == 0 and j == 3) {
                    // SAS PROBMC gives 0.94999082319291 at its own 95%
                    // Tukey cutoff. Check the SAS limits and independently
                    // check 95% coverage at the engine cutoff below.
                    const tol: f64 = switch (case.method) {
                        .tukey => 2e-4,
                        .smm => 2e-7,
                        else => 1e-9,
                    };
                    try t.expectApproxEqAbs(case.lower, d.lower, tol);
                    try t.expectApproxEqAbs(-7 - case.lower, d.upper, tol);
                }
                k += 1;
            }
        }
    }
    var control = try Family.init(&table, &levels, .{ .method = .dunnett, .control = 0 });
    defer control.deinit();
    try t.expectEqual(3, control.count);
    // Nested adaptive R integration over control and chi-square.
    try t.expectApproxEqAbs(@as(f64, 2.592437934742547), control.critical, 1e-9);
    for ([_]f64{ 0.81030156992209, 0.14260025136592, 0.09854465332361 }, 1..) |p, i| {
        const d = try control.difference(i, 0);
        try t.expectApproxEqAbs(p, d.adjusted_p.?, 1e-10);
        if (i == 3) try t.expectApproxEqAbs(@as(f64, -0.5903061588495), d.lower, 1e-4);
    }
    try t.expectError(error.InvalidControl, control.difference(1, 2));
    try t.expectError(error.InvalidControl, Family.init(&table, &levels, .{ .method = .dunnett }));
    try t.expectError(error.InvalidControl, Family.init(&table, &levels, .{ .method = .tukey, .control = 1 }));
    // Separate random number streams. At 100,000 draws, 0.012
    // exceeds five combined Monte Carlo standard errors at p=0.5.
    try t.expectError(error.InsufficientSamples, Family.init(&table, &levels, .{ .method = .simulate, .samples = 5 }));
    try t.expectError(error.OutOfMemory, Family.init(&table, &levels, .{ .method = .simulate, .samples = 100000 }));
    budget.limit = 1024 * 1024;
    var prior: f64 = 0;
    for (0..2) |replay| {
        var simulated = try Family.init(&table, &levels, .{ .method = .simulate, .samples = 100000, .seed = 94 });
        defer simulated.deinit();
        if (replay == 1) try t.expectEqual(prior, simulated.critical);
        prior = simulated.critical;
        const ps = [_]f64{ 0.90136, 0.22963, 0.16521, 0.51466, 0.39625, 0.99813 };
        var k: usize = 0;
        for (0..4) |i| {
            for (i + 1..4) |j| {
                const diff = try simulated.difference(i, j);
                try t.expectApproxEqAbs(ps[k], diff.adjusted_p.?, 0.012);
                if (i == 0 and j == 3) try t.expectApproxEqAbs(@as(f64, -8.0878840616674), diff.lower, 0.1);
                k += 1;
            }
        }
    }
    for (std.enums.values(Method)) |method| {
        var pair = try Family.init(&table, levels[0..2], .{ .method = method, .control = if (method == .dunnett) 1 else null });
        defer pair.deinit();
        const d = try pair.difference(0, 1);
        try t.expectEqual(d.raw.p_value, d.adjusted_p);
        try t.expectEqual(d.raw.lower, d.lower);
    }
}

test "model adjustments SAS incomplete nine-cell family has ten estimable comparisons" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try generate(2);
    defer ds.deinit();
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 2 });
    defer input.deinit();
    const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
    defer b.deinit();
    const classes = [_]design.Effect{ .{ .store = a, .reference = 2 }, .{ .store = b, .reference = 0 } };
    var rows = try design.Reader.open(&budget, &input, .{ .response = 3, .classes = &classes, .interactions = &.{.{ .classes = &classes }} });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    var table = try Margins.init(&rows, &fit, null, 0.05);
    defer table.deinit();
    var cells: [9][2]Level = undefined;
    var levels: [9][]const Level = undefined;
    for (&cells, &levels, 0..) |*cell, *setting, i| {
        cell.* = .{ .{ .column = 0, .rank = i / 3 }, .{ .column = 1, .rank = i % 3 } };
        setting.* = cell;
    }
    for ([_]Method{ .bon, .scheffe, .tukey }, [_]f64{ 0.44611772773552, 0.37257707475714, 0.24657460681564 }, [_]f64{ -10.6448696053, -11.153459065461, -10.364781202051 }) |method, p, lower| {
        var family = try Family.init(&table, &levels, .{ .method = method });
        defer family.deinit();
        try t.expectEqual(10, family.count);
        try t.expectEqual(5, family.participating);
        if (method == .scheffe) try t.expectEqual(4, family.rank);
        const d = try family.difference(0, 1);
        try t.expectApproxEqAbs(p, d.adjusted_p.?, 1e-10);
        try t.expectApproxEqAbs(lower, d.lower, @as(f64, if (method == .tukey) 2e-5 else 1e-9));
        try t.expectError(error.NonEstimable, family.difference(0, 2));
    }
}

test "model adjustments empty cells cancel in differences after save and restore" {
    var budget = Budget{ .parent = t.allocator, .limit = 192 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        const ds = try sample(&.{ "a", "b", "c", "y" });
        defer ds.deinit();
        for (0..3) |i| {
            for (0..3) |j| {
                if (i == j) continue;
                for (0..3) |k| {
                    for (0..2) |r| try ds.appendRow(&.{ num(i), num(j), num(k), num(2 * i + 3 * j + 4 * k + r) });
                }
            }
        }
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 }, .max_batch = 2 });
        defer input.deinit();
        const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
        defer a.deinit();
        const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
        defer b.deinit();
        const c = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 2 });
        defer c.deinit();
        const classes = [_]design.Effect{ .{ .store = a, .reference = 0 }, .{ .store = b, .reference = 0 }, .{ .store = c, .reference = 0 } };
        var model = try stream.FittedModel.train(&budget, &input, .{ .response = 3, .classes = &classes, .interactions = &.{.{ .classes = classes[0..2] }} }, .least_squares);
        defer model.deinit();
        try model.save(t.io, tmp.dir, "incomplete", .{});
    }
    var stored = try stream.FittedModel.restore(&budget, t.io, tmp.dir, "incomplete");
    defer stored.deinit();
    const test_a = try stream.effects.storedTest(&stored, 0);
    try t.expectEqual(2, test_a.df);
    try t.expectApproxEqAbs(@as(f64, 72), test_a.ss.?, 1e-8);
    var table = try Margins.stored(&stored, &.{}, 0.05);
    defer table.deinit();
    const levels = [_][]const Level{ &.{.{ .column = 2, .rank = 0 }}, &.{.{ .column = 2, .rank = 1 }}, &.{.{ .column = 2, .rank = 2 }} };
    for (levels) |level| try t.expectError(error.NonEstimable, table.mean(level));
    var family = try Family.init(&table, &levels, .{ .method = .scheffe });
    defer family.deinit();
    try t.expectEqual(3, family.count);
    try t.expectEqual(2, family.rank);
    try t.expectApproxEqAbs(@as(f64, -4), (try family.difference(0, 1)).raw.estimate, 1e-10);
    const used = budget.used;
    budget.limit = used + 1;
    try t.expectError(error.OutOfMemory, Family.init(&table, &levels, .{ .method = .bon }));
    try t.expectError(error.OutOfMemory, stream.effects.storedTest(&stored, 0));
    try t.expectEqual(used, budget.used);
}

test "model adjustments GLM normal limits and one-factor correlation" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "g", "y" });
    defer ds.deinit();
    for (0..3) |g| {
        for (1..5) |i| try ds.appendRow(&.{ num(g), num(i + g) });
    }
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 }, .max_batch = 2 });
    defer input.deinit();
    const g = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer g.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .classes = &.{.{ .store = g, .reference = 2 }} });
    defer rows.deinit();
    var fit = try stream.glm.fit(&rows, .{ .family = .poisson_log, .covariance = true });
    defer fit.deinit();
    var table = try Margins.init(&rows, &fit, null, 0.05);
    defer table.deinit();
    const levels = [_][]const Level{ &.{.{ .column = 0, .rank = 0 }}, &.{.{ .column = 0, .rank = 1 }}, &.{.{ .column = 0, .rank = 2 }} };
    for ([_]Method{ .bon, .sidak, .tukey, .scheffe, .smm, .dunnett }) |method| {
        var family = try Family.init(&table, &levels, .{ .method = method, .control = if (method == .dunnett) 2 else null });
        defer family.deinit();
        const d = try family.difference(0, 2);
        try t.expectApproxEqAbs(@log(2.5 / 4.5), d.raw.estimate, 1e-8);
        try t.expect(d.adjusted_p.? >= d.raw.p_value.? and d.adjusted_p.? <= 1);
        try t.expect(d.lower < d.raw.lower and d.upper > d.raw.upper);
        if (method == .scheffe) try t.expectApproxEqAbs(@sqrt(-2 * @log(0.05)), family.critical, 1e-9);
        if (method == .smm) {
            var sidak = try Family.init(&table, &levels, .{ .method = .sidak });
            defer sidak.deinit();
            try t.expectApproxEqAbs(sidak.critical, family.critical, 1e-9);
        }
    }
}

test "model effects fully disconnected diagonal has no separate main or interaction tests" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "a", "b", "y" });
    defer ds.deinit();
    for (0..3) |i| {
        for (0..2) |r| try ds.appendRow(&.{ num(i), num(i), num(3 * i + r) });
    }
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 }, .max_batch = 2 });
    defer input.deinit();
    const a = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer a.deinit();
    const b = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 1 });
    defer b.deinit();
    const classes = [_]design.Effect{ .{ .store = a, .reference = 0 }, .{ .store = b, .reference = 2 } };
    var rows = try design.Reader.open(&budget, &input, .{ .response = 2, .classes = &classes, .interactions = &.{.{ .classes = &classes }} });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    for (0..3) |i| {
        const result = try stream.effects.testEffect(&rows, &fit, .type_iii, i);
        try t.expectEqual(0, result.df);
        try t.expect(result.statistic == null and result.p_value == null);
    }
    var table = try Margins.init(&rows, &fit, null, 0.05);
    defer table.deinit();
    try t.expectError(error.EmptyHypothesis, Family.init(&table, &.{ &.{.{ .column = 0, .rank = 0 }}, &.{.{ .column = 0, .rank = 1 }} }, .{ .method = .sidak }));
}
