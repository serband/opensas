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
            if (id == 4 and i == 0) try t.expectError(error.UnsupportedTypeIV, stream.effects.testEffect(&rows, &fit, .type_iv, i));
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
    try t.expect(!control.dunnett_hsu);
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
    try checkDirectional(&table, &levels);
    try checkStepdown(&table, &levels);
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
    var holm = try Family.init(&table, &levels, .{ .method = .bon, .stepdown = true });
    defer holm.deinit();
    try t.expectEqual(10, holm.count);
    try t.expectEqual(5, holm.participating);
    try t.expectError(error.NonEstimable, holm.difference(0, 2));
    const ids = [_]usize{ 0, 1, 3, 4, 8 };
    const expected = [_]f64{ 0.13383531832065, 0.11931307442382, 0.00141631458855, 9.28868093553e-11, 0.76376053737897, 0.11931307442382, 1.043561237424e-9, 0.13383531832065, 1.783239333975e-9, 5.185433402666e-7 };
    var k: usize = 0;
    for (ids, 0..) |i, pos| {
        for (ids[pos + 1 ..]) |j| {
            const d = try holm.difference(i, j);
            try t.expectApproxEqAbs(expected[k], d.adjusted_p.?, 1e-12);
            k += 1;
        }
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

test "model adjustments SAS Dunnett-Hsu correlated LS-means with two choices of control" {
    try checkAncovaDunnett(1, .{ 0.99771862495614, 0.99999818697506, 0.90191055084564, 0.89816211443792 }, .{ -5.82459212228169, -7.47844101409265, -9.21768622312247, -13.7482661718502 });
    try checkAncovaDunnett(2, .{ 0.99999942033752, 0.99863404605488, 0.75186035851345, 0.84134688989534 }, .{ -7.98830820880037, -6.50877076389134, -4.34336233300819, -8.64151096469439 });
    try checkAncovaDunnett(3, .{ 0.99709214175525, 0.99831570176237, 0.77192886265302, 0.50579709920418 }, .{ -5.72810909369546, -5.37337239611847, -3.26644922462022, -2.61459851706918 });
    try checkAncovaDunnett(4, .{ 0.99650721366989, 0.99980319729206, 0.7821246701645, 0.58783381914484 }, .{ -5.68491628762073, -5.56569193167663, -3.83029185455141, -3.48670086210462 });
}

fn checkAncovaDunnett(id: usize, expected_p: [4]f64, expected_lower: [4]f64) !void {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "g", "x", "y" });
    defer ds.deinit();
    for (1..6) |grp| {
        for (1..5 + grp) |i| {
            const x = i + switch (id) {
                1, 2 => grp * grp,
                3 => (grp * 7) % 3,
                4 => grp,
                else => unreachable,
            };
            const y = grp + 2 * x + (7 * i + 3 * grp) % 11;
            try ds.appendRow(&.{ num(grp), num(x), num(y) });
        }
    }
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 }, .max_batch = 2 });
    defer input.deinit();
    const g = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer g.deinit();
    const classes = [_]design.Effect{.{ .store = g }};
    var rows = try design.Reader.open(&budget, &input, .{ .response = 2, .numeric = &.{1}, .classes = &classes });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    var table = try Margins.init(&rows, &fit, &.{}, 0.05);
    defer table.deinit();
    const levels = [_][]const Level{
        &.{.{ .column = 0, .rank = 0 }},
        &.{.{ .column = 0, .rank = 1 }},
        &.{.{ .column = 0, .rank = 2 }},
        &.{.{ .column = 0, .rank = 3 }},
        &.{.{ .column = 0, .rank = 4 }},
    };
    const control: usize = if (id == 2) 2 else 0;
    const before = budget.used;
    budget.limit = before + 160;
    try t.expectError(error.OutOfMemory, Family.init(&table, &levels, .{ .method = .dunnett, .control = control }));
    try t.expectEqual(before, budget.used);
    budget.limit = 96 * 1024;
    var family = try Family.init(&table, &levels, .{ .method = .dunnett, .control = control });
    defer family.deinit();
    try t.expectEqual(expected_p.len, family.count);
    try t.expect(family.dunnett_hsu);
    // Independent R lm, BFGS and adaptive integration over the common
    // normal and chi-square scale. P(all four covered) = 0.95.
    const cutoffs = [_]f64{ 2.455230809498, 2.565083900106, 2.552424434147, 2.531394647116 };
    try t.expectApproxEqAbs(cutoffs[id - 1], family.critical, 1e-8);
    for (expected_p, expected_lower, 0..) |p, lower, i| {
        errdefer std.debug.print("ANCOVA {d}, comparison {d}\n", .{ id, i });
        const d = try family.difference(if (i < control) i else i + 1, control);
        try t.expectApproxEqAbs(p, d.adjusted_p.?, 1e-8);
        try t.expectApproxEqAbs(lower, d.lower, 1e-5);
    }
}

// tests/fixtures/stat/stream_nelson.sas, GLIMMIX on SAS OnDemand 9.4 M9.
// The critical values below are independently integrated in R.
test "model adjustments average contrasts and Nelson simultaneous intervals" {
    try checkAverage(1, &.{ 0.61690302601158, 0.61690302601158 }, -3.83228630211142, 2.3646242516);
    try checkAverage(2, &.{ 0.22081707163725, 0.54866538844228, 0.05359002134172 }, -6.47739137157686, 2.6665692385127);
    try checkAverage(3, &.{ 0.00327643302644, 0.00686662901624, 0.92116449066925, 4.6309805281641e-6 }, -10.273060127645, 2.7100281651517);
    try checkAverage(4, &.{ 0.00493217899788, 0.06279919349533, 0.99660717673925, 0.00004011428831 }, -8.44982842422113, 2.7433650660472);
    // Extreme tails and correlated means.
    try checkAverage(5, &.{}, null, null);
    try checkAverage(6, &.{ 0.77674517996906, 0.61131343261168, 0.98710600606582, 0.28109885194477 }, -14.4360009644194, 2.6943024268636);
}

fn checkAverage(id: usize, probabilities: []const f64, lower: ?f64, critical: ?f64) !void {
    const Average = stream.adjustments.Average;
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "g", "y", "x" });
    defer ds.deinit();
    const k: usize = switch (id) {
        1 => 2,
        2 => 3,
        5 => 5,
        else => 4,
    };
    var means: [5]f64 = undefined;
    var counts: [5]f64 = undefined;
    var total: f64 = 0;
    var sum: f64 = 0;
    var sse: f64 = 0;
    for (1..k + 1) |i| {
        const n = if (id == 4) 5 else i + 3;
        const m: f64 = @floatFromInt(n);
        var ysum: f64 = 0;
        var ysq: f64 = 0;
        for (1..n + 1) |j| {
            const y = i * i + (i * 3 + 7 * j) % 11;
            try ds.appendRow(&.{ num(i), num(y), num(i * i + j) });
            ysum += @floatFromInt(y);
            ysq += @floatFromInt(y * y);
        }
        counts[i - 1] = m;
        means[i - 1] = ysum / m;
        total += m;
        sum += ysum;
        sse += ysq - ysum * ysum / m;
    }
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 }, .max_batch = 2 });
    defer input.deinit();
    const g = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer g.deinit();
    var rows = try design.Reader.open(&budget, &input, .{
        .response = 1,
        .numeric = if (id == 6) &.{2} else &.{},
        .classes = &.{.{ .store = g, .reference = if (id == 4) 1 else null }},
    });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    var table = try Margins.init(&rows, &fit, &.{}, 0.05);
    defer table.deinit();
    var groups: [5]Level = undefined;
    var levels: [5][]const Level = undefined;
    for (0..k) |i| {
        groups[i] = .{ .column = 0, .rank = i };
        levels[i] = groups[i..][0..1];
    }
    try t.expectError(error.EmptyHypothesis, Average.init(&table, levels[0..1]));
    const used = budget.used;
    budget.limit = used + k * @sizeOf(f64);
    try t.expectError(error.OutOfMemory, Average.init(&table, levels[0..k]));
    try t.expectEqual(used, budget.used);
    budget.limit = 96 * 1024;
    var avg = try Average.init(&table, levels[0..k]);
    defer avg.deinit();
    try t.expectError(error.InvalidComparison, avg.difference(k));
    const estimates = [_]f64{ -3.55431324528587, -2.94067688164951, 0.22598978501712, 7.1242581832855 };
    const errors = [_]f64{ 4.03874350941534, 2.56042864480512, 0.74544625294725, 4.09489916873625 };
    const mse = sse / (total - @as(f64, @floatFromInt(k)));
    for (0..k) |i| {
        const d = try avg.difference(i);
        const estimate = if (id == 6) estimates[i] else means[i] - sum / total;
        const se = if (id == 6) errors[i] else @sqrt(mse * (1 / counts[i] - 1 / total));
        try t.expectApproxEqAbs(estimate, d.estimate, 1e-10);
        try t.expectApproxEqAbs(se, d.se, 1e-10);
    }
    if (id == 5) {
        const test5 = try avg.nelson();
        try t.expectApproxEqAbs(@as(f64, 2.74346299164996), test5.critical, 5e-5);
        for ([_]f64{ 3.2380498977691e-6, 3.0272998614577e-6, 0.00201415394766, 0.04109813195612, 4.9494066622912e-8 }, 0..) |sas, i| {
            const d = try test5.difference(i);
            const p = d.adjusted_p.?;
            // M9 overstates these extreme tails by about 4.94e-8.
            // A union of five events cannot exceed five marginal tails.
            // Independent pair intersections give a second-order lower
            // bound and a spanning-tree upper bound for the last tail.
            if (i == 4) try t.expect(p >= 6.89700995e-11 and p <= 6.9046254e-11);
            try t.expect(p >= d.raw.p_value.? and p <= 5 * d.raw.p_value.?);
            try t.expectApproxEqAbs(sas, p, 5e-8);
        }
        return;
    }

    const nelson = try avg.nelson();
    try t.expectEqual(id == 6, nelson.hsu);
    try t.expectApproxEqAbs(critical.?, nelson.critical, 1e-8);
    try t.expectError(error.InvalidComparison, nelson.difference(k));
    for (probabilities, 0..) |p, i| {
        const d = try nelson.difference(i);
        try t.expectApproxEqAbs(p, d.adjusted_p.?, @as(f64, if (id == 2) 5e-7 else if (id == 6) 1e-7 else 1e-8));
        if (i == 0) try t.expectApproxEqAbs(lower.?, d.lower, 3e-5 * d.raw.se);
        try t.expectApproxEqAbs(d.raw.estimate, (d.lower + d.upper) / 2, 1e-12);
    }
}

// SAS OnDemand 9.4 M9, stream_nelson.sas. Reversing the settings
// changes which level supplies the Hsu control differences.
test "model adjustments average larger and correlated Nelson families" {
    const Case = struct { id: usize, n: usize, critical: f64, p: [3]f64 };
    const cases = [_]Case{
        .{ .id = 11, .n = 5, .critical = 2.74346299164996, .p = .{ 0.97807882121726, 0.72899975693743, 0.40702925666097 } },
        .{ .id = 12, .n = 6, .critical = 2.773555474302, .p = .{ 0.90037858185898, 0.50073651894503, 0.18585629442481 } },
        .{ .id = 13, .n = 8, .critical = 2.8275923473316, .p = .{ 0.59111008392176, 0.16472375903176, 0.02919999352799 } },
        .{ .id = 14, .n = 12, .critical = 2.9165150691193, .p = .{ 0.02809886192058, 0.00136885033762, 7.7520136698706e-7 } },
        .{ .id = 15, .n = 4, .critical = 2.72509627795455, .p = .{ 0.99999689503541, 0.90362299941756, 0.58171842148047 } },
        .{ .id = 16, .n = 4, .critical = 2.72165400129733, .p = .{ 0.99661467314002, 0.96264528708842, 0.79357621746389 } },
        .{ .id = 17, .n = 4, .critical = 2.69432502801071, .p = .{ 0.9603909117987, 0.99774701596271, 0.99915302356027 } },
        .{ .id = 18, .n = 5, .critical = 2.75162116410287, .p = .{ 0.99780006018393, 0.82488725759379, 0.59141764687925 } },
        .{ .id = 19, .n = 6, .critical = 2.77782030307781, .p = .{ 0.99710713678575, 0.81935524144379, 0.65966113500728 } },
        .{ .id = 31, .n = 4, .critical = 2.71335602166264, .p = .{ 0.99918899092871, 0.9360944816603, 0.96191896813039 } },
        .{ .id = 32, .n = 4, .critical = 2.72455095855185, .p = .{ 0.79432494355718, 0.89923663975796, 0.99663043259821 } },
        .{ .id = 33, .n = 3, .critical = 2.69930615017975, .p = .{ 0.99393638454771, 0.97997794713554, 0.94451080618247 } },
        .{ .id = 34, .n = 3, .critical = 2.69983382079166, .p = .{ 0.99386460153263, 0.97788808851562, 0.94139672985771 } },
    };
    for (cases) |case| {
        const k = case.n;
        var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
        defer std.debug.assert(budget.used == 0);
        const ds = try sample(&.{ "g", "y", "x" });
        defer ds.deinit();
        for (1..k + 1) |g| {
            for (1..4 + g) |j| {
                const x = j + switch (case.id) {
                    16, 19, 32, 33 => g,
                    17, 31 => g * g,
                    else => 0,
                };
                try ds.appendRow(&.{ num(g), num(g + (3 * g + 7 * j) % 11), num(x) });
            }
        }
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2 }, .max_batch = 2 });
        defer input.deinit();
        const g = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
        defer g.deinit();
        var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = if (case.id >= 15) &.{2} else &.{}, .classes = &.{.{ .store = g, .reference = 1 }} });
        defer rows.deinit();
        var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
        defer fit.deinit();
        var table = try Margins.init(&rows, &fit, null, 0.05);
        defer table.deinit();
        var groups: [12]Level = undefined;
        var levels: [12][]const Level = undefined;
        for (0..k) |i| {
            groups[i] = .{ .column = 0, .rank = if (case.id >= 31) k - i - 1 else i };
            levels[i] = groups[i..][0..1];
        }
        var avg = try stream.adjustments.Average.init(&table, levels[0..k]);
        defer avg.deinit();
        if (case.id == 18) {
            const current = budget.used;
            budget.limit = current + 2 * k * @sizeOf(f64);
            try t.expectError(error.OutOfMemory, avg.nelson());
            try t.expectEqual(current, budget.used);
            budget.limit = 96 * 1024;
        }
        const adjusted = try avg.nelson();
        try t.expectEqual(case.id >= 15, adjusted.hsu);
        // With only two control differences the individual loadings
        // are not identifiable. Use equal magnitudes and record the
        // larger discrepancy from SAS for these three-mean cases.
        const cutoff_tol: f64 = if (k == 3) 0.0011 else 5e-5;
        const p_tol: f64 = if (k == 3) 8e-5 else 1e-7;
        try t.expectApproxEqAbs(case.critical, adjusted.critical, cutoff_tol);
        for ([_]usize{ 0, 1, k - 1 }, case.p) |i, p| {
            const d = try adjusted.difference(i);
            try t.expectApproxEqAbs(p, d.adjusted_p.?, p_tol);
        }
    }
}

// GLIMMIX ODS Diffs from stream_control_steps.sas. SAS prints
// CONTROLL with control first, and CONTROLU with control last.
fn checkDirectional(table: *Margins, levels: []const []const Level) !void {
    try t.expectError(error.InvalidControl, Family.init(table, levels, .{ .side = .lower, .method = .bon }));
    try t.expectError(error.InvalidAdjustment, Family.init(table, levels, .{ .stepdown = true, .method = .none }));
    const Case = struct { opts: stream.adjustments.Options, p: [3]f64, lower: f64 };
    const cases = [_]Case{
        .{ .opts = .{ .method = .dunnett, .side = .upper, .control = 1 }, .p = .{ 0.92010587973907, 0.19492427374146, 0.14152723270769 }, .lower = -4.99133789331512 },
        .{ .opts = .{ .method = .dunnett, .side = .lower, .control = 1 }, .p = .{ 0.457752230124, 0.98381801802853, 0.99049368957769 }, .lower = -2.65800455998179 },
        .{ .opts = .{ .method = .sidak, .side = .lower, .control = 1 }, .p = .{ 0.58213993549747, 0.9992414319888, 0.99974080035408 }, .lower = -2.83965635790012 },
        .{ .opts = .{ .method = .smm, .side = .upper, .control = 1 }, .p = .{ 1, 0.4370218397274, 0.3223718615419 }, .lower = -5.75265152782379 },
        .{ .opts = .{ .method = .scheffe, .side = .upper, .control = 1 }, .p = .{ 1, 0.59236414894177, 0.47750542951149 }, .lower = -6.56422445775247 },
        .{ .opts = .{ .method = .dunnett, .side = .upper, .control = 1, .stepdown = true }, .p = .{ 0.74761319121388, 0.15285800783984, 0.14152723270769 }, .lower = -4.99133789331512 },
        .{ .opts = .{ .method = .simulate, .side = .upper, .control = 1, .stepdown = true, .samples = 100000 }, .p = .{ 0.74761319121388, 0.15190894544591, 0.14130915368011 }, .lower = -5.00578072032298 },
    };
    const raw = [_]f64{ 0.74761319121388, 0.09120070065873, 0.06375948511805 };
    for (cases) |c| {
        errdefer std.debug.print("directional {any}\n", .{c.opts});
        var family = try Family.init(table, levels, c.opts);
        defer family.deinit();
        if (c.opts.method == .dunnett) try t.expectApproxEqAbs(@as(f64, 2.2443929393643), family.critical, 1e-9);
        const sim = c.opts.method == .simulate;
        const p_tol: f64 = if (sim) 0.012 else 1e-10;
        const limit_tol: f64 = if (sim) 0.1 else if (c.opts.method == .dunnett) 1.5e-4 else 1e-4;
        for ([_]usize{ 0, 2, 3 }, raw, c.p) |i, p, adj| {
            const l = if (c.opts.side == .upper) i else 1;
            const r = if (c.opts.side == .upper) 1 else i;
            const d = try family.difference(l, r);
            const flipped = try family.difference(r, l);
            try t.expectApproxEqAbs(if (c.opts.side == .upper) p else 1 - p, d.raw.p_value.?, 1e-12);
            try t.expectApproxEqAbs(adj, d.adjusted_p.?, p_tol);
            if (i == 0) try t.expectApproxEqAbs(c.lower, d.lower, limit_tol);
            try t.expectApproxEqAbs(d.adjusted_p.?, flipped.adjusted_p.?, 1e-12);
            try t.expectEqual(std.math.inf(f64), d.upper);
            try t.expectEqual(-std.math.inf(f64), flipped.lower);
            try t.expectEqual(-d.lower, flipped.upper);
            try t.expectEqual(-d.raw.lower, flipped.raw.upper);
        }
    }
    var single = try Family.init(table, levels[0..2], .{ .method = .dunnett, .control = 1, .side = .upper });
    defer single.deinit();
    const d = try single.difference(0, 1);
    try t.expectEqual(d.raw.p_value, d.adjusted_p);
    try t.expectEqual(d.raw.lower, d.lower);
    try t.expectApproxEqAbs(@as(f64, -4.1682), d.lower, 5e-5);
}

fn checkStepdown(table: *Margins, levels: []const []const Level) !void {
    const methods = [_]Method{ .bon, .sidak, .simulate, .tukey, .scheffe, .smm };
    const refs = [_][6]f64{
        .{ 1, 0.32364373151994, 0.26144096616965, 0.5472042039524, 0.51007588094447, 1 },
        .{ 0.75475083014751, 0.2843710011291, 0.23456270336685, 0.45346193443423, 0.42053932001796, 0.86536020019949 },
        .{ 0.74692954607263, 0.21077468896281, 0.16450464378375, 0.40071668369354, 0.33313344292648, 0.86536020019949 },
        .{ 0.7482403943774, 0.23251943768068, 0.16604179269706, 0.51781816636181, 0.39949961917309, 0.86536020019949 },
        .{ 0.79413595887964, 0.30145387886014, 0.22516105454703, 0.59236414894177, 0.47750542951149, 0.86536020019949 },
        .{ 0.7482403943774, 0.26352872420204, 0.21434579102759, 0.4370218397274, 0.39761219689166, 0.86536020019949 },
    };
    for (methods, refs) |method, ps| {
        errdefer std.debug.print("stepdown {s}\n", .{@tagName(method)});
        const opts = stream.adjustments.Options{ .method = method, .stepdown = true, .samples = 100000 };
        var family = try Family.init(table, levels, opts);
        defer family.deinit();
        const tol: f64 = if (method == .simulate) 0.012 else 1e-10;
        var k: usize = 0;
        for (0..4) |i| {
            for (i + 1..4) |j| {
                const d = try family.difference(j, i);
                try t.expectApproxEqAbs(ps[k], d.adjusted_p.?, tol);
                if (k == 0 and method == .bon) try t.expectApproxEqAbs(@as(f64, -6.39636233262597), -d.upper, 1e-9);
                k += 1;
            }
        }
    }
    var ctrl = try Family.init(table, levels, .{ .method = .dunnett, .stepdown = true, .control = 1 });
    defer ctrl.deinit();
    for ([_]usize{ 0, 2, 3 }, [_]f64{ 0.50477361757224, 0.30325359138565, 0.28096123323162 }) |i, p| {
        try t.expectApproxEqAbs(p, (try ctrl.difference(i, 1)).adjusted_p.?, 1e-10);
    }
}

test "model adjustments ties use the same remaining family, including zero comparisons" {
    var budget = Budget{ .parent = t.allocator, .limit = 96 * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sample(&.{ "g", "y" });
    defer ds.deinit();
    for (1..6) |g| {
        for (1..5) |j| try ds.appendRow(&.{ num(g), num((g -| 2) + j) });
    }
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 }, .max_batch = 2 });
    defer input.deinit();
    const g = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 });
    defer g.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .classes = &.{.{ .store = g, .reference = 2 }} });
    defer rows.deinit();
    var fit = try design.leastSquaresWithOptions(&rows, .{ .covariance = true });
    defer fit.deinit();
    var table = try Margins.init(&rows, &fit, null, 0.05);
    defer table.deinit();
    const levels = [_][]const Level{
        &.{.{ .column = 0, .rank = 0 }}, &.{.{ .column = 0, .rank = 1 }}, &.{.{ .column = 0, .rank = 2 }}, &.{.{ .column = 0, .rank = 3 }}, &.{.{ .column = 0, .rank = 4 }},
    };
    const used = budget.used;
    budget.limit = used + 64;
    try t.expectError(error.OutOfMemory, Family.init(&table, &levels, .{ .method = .bon, .stepdown = true }));
    try t.expectEqual(used, budget.used);
    budget.limit = 96 * 1024;
    var holm = try Family.init(&table, &levels, .{ .method = .bon, .stepdown = true });
    defer holm.deinit();
    const ps = [_]f64{ 1, 1, 0.35731938981136, 0.04996958856612, 1, 0.35731938981136, 0.04996958856612, 1, 0.35731938981136, 1 };
    var k: usize = 0;
    for (0..5) |i| {
        for (i + 1..5) |j| {
            const d = try holm.difference(i, j);
            try t.expectApproxEqAbs(ps[k], d.adjusted_p.?, 1e-11);
            k += 1;
        }
    }
    var one = try Family.init(&table, &levels, .{ .method = .bon, .control = 0, .side = .upper, .stepdown = true });
    defer one.deinit();
    var dun = try Family.init(&table, &levels, .{ .method = .dunnett, .control = 0, .side = .upper });
    defer dun.deinit();
    const bonp = [_]f64{ 0.5, 0.29059925617287, 0.06699738558963, 0.00999391771322 };
    const dunp = [_]f64{ 0.8, 0.34412858539678, 0.06717773322122, 0.00840331772018 };
    var prev: f64 = 1;
    for (bonp, dunp, 1..) |p, q, i| {
        const d = try one.difference(i, 0);
        try t.expectApproxEqAbs(p, d.adjusted_p.?, 1e-10);
        try t.expect(prev >= d.adjusted_p.?);
        prev = d.adjusted_p.?;
        try t.expectApproxEqAbs(q, (try dun.difference(i, 0)).adjusted_p.?, 1e-10);
    }
}
