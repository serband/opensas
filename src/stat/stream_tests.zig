const std = @import("std");
const t = std.testing;
const stream = @import("stream.zig");
const design = stream.design;
const Value = @import("../value.zig").Value;
const Dataset = @import("../dataset.zig").Dataset;
const Budget = @import("../engine/budget.zig").Budget;
const reg = @import("reg_fit.zig");

test "streamed foundation: spilled CLASS matches resident labels, minima, special missings and ties" {
    const ds = try Dataset.createOwned(t.allocator, "levels");
    defer ds.deinit();
    _ = try ds.addColumn("x", .num);
    _ = try ds.addColumn("c", .char);
    ds.setLen("c", 24);
    _ = try ds.addColumn("f", .num);
    for (0..1602) |i| {
        var buf: [24]u8 = undefined;
        const j = (i * 31) % 801;
        const text = try std.fmt.bufPrint(&buf, " {d:0>15}{s}", .{ j, if (i < 801) "Z" else "A" });
        const x: f64 = @as(f64, @floatFromInt(j)) + (if (i < 801) @as(f64, 0.4) else 0.1);
        try ds.appendRow(&.{ .{ .num = x }, .{ .str = text }, .{ .num = @floatFromInt(1 + j % 4) } });
    }
    const extra = [_]Value{ Value.missing, Value.specialMissing('A'), Value.specialMissing('_'), .{ .num = -0.0 }, .{ .num = 0 }, .{ .num = 1.0000000000001 }, .{ .num = 1.0000000000002 } };
    for (extra, 0..) |x, i| {
        try ds.appendRow(&.{ x, .{ .str = if (i == 0) "123456789012345 z" else "123456789012345" }, .{ .num = 1 } });
    }
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    for ([_]usize{ 0, 0, 1, 1 }, 0..) |column, test_id| {
        if (test_id == 1) ds.setFormat("x", "6.0");
        var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{
            .columns = &.{ 0, 1, 2 },
            .roles = .{ .frequency = 2 },
            .max_batch = 11,
        });
        defer input.deinit();
        const membership = stream.classes.Dictionary.Membership{ .missing = .include, .truncate = test_id >= 2 };
        const ordering = ([_]stream.classes.Order{ .internal, .freq, .formatted, .data })[test_id];
        const ties: stream.classes.FreqTies = if (test_id == 1) .shell_formatted else .internal;
        var expected = stream.classes.Dictionary.init(t.allocator, ds.columns.items[column], membership);
        defer expected.deinit();
        for (ds.rows.items, 0..) |row, i| _ = try expected.add(row[column], row[2].num, i);
        const levels = try expected.seal(ordering, ties);
        var actual = try stream.ClassStore.build(&budget, t.io, &input, .{
            .column = column,
            .membership = membership,
            .ordering = ordering,
            .ties = ties,
        });
        defer actual.deinit();
        try t.expect(actual.diskBytes() > 0);
        try t.expectEqual(levels.len, actual.count);
        for (levels, 0..) |want, rank| {
            const item = try actual.level(rank);
            try t.expectEqualStrings(want.label, item.label);
            try t.expectEqual(want.frequency, item.frequency);
            try t.expectEqual(want.first_row, item.first_row);
            try t.expectEqual(.eq, @import("../proc.zig").cmpValue(want.value, item.value));
        }
        try t.expectError(error.InvalidRank, actual.level(actual.count));
        while (try input.next()) |obs| {
            const x = obs.cells[column];
            try t.expectEqual(try expected.lookup(x), try actual.lookup(x));
        }
    }
}

test "streamed foundation: spilled failure closes scratch, rewinds to first observation and allows retry" {
    const ds = try Dataset.createOwned(t.allocator, "levels");
    defer ds.deinit();
    _ = try ds.addColumn("k", .num);
    _ = try ds.addColumn("f", .num);
    for (0..1800) |i| try ds.appendRow(&.{ .{ .num = @floatFromInt(i) }, .{ .num = if (i == 1799) -1 else 1 } });
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1 }, .roles = .{ .frequency = 1 } });
    defer input.deinit();
    const used = budget.used;
    try t.expectError(error.ExecError, stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0 }));
    try t.expectEqual(used, budget.used);
    try t.expectEqual(1, (try input.next()).?.source_number);
    var store = try stream.ClassStore.build(&budget, t.io, &input, .{ .column = 0, .policy = .{ .frequency = .truncate_positive } });
    defer store.deinit();
    try t.expectEqual(1799, store.count);
    const Abort = struct {
        pub fn emit(_: *@This(), _: usize, _: stream.aggregate.Moments) !void {
            return error.Stop;
        }
    };
    var sink = Abort{};
    const before = budget.used;
    try t.expectError(error.Stop, stream.aggregate.summarize(&input, store, 1, &sink));
    try t.expectEqual(before, budget.used);
    try t.expectEqual(1, (try input.next()).?.source_number);
}

test "streamed foundation: weighted solution agrees with exact rational estimates and resident REG with an interior alias" {
    const ds = try Dataset.createOwned(t.allocator, "fit");
    defer ds.deinit();
    for ([_][]const u8{ "x", "z", "y", "f", "w" }) |name| _ = try ds.addColumn(name, .num);
    const y = [_]f64{ 2.1, 3.2, 7.8, 9.3, 13.9, 15.4, 20.2, 20.7 };
    const freq = [_]f64{ 2, 1, 3, 2, 1, 4, 2, 1 };
    const weights = [_]f64{ 1.5, 1.25, 0.5, 2.0 / 3.0, 1.75, 0.5, 1.25, 1.5 };
    var x: [32]f64 = undefined;
    var fw: [8]f64 = undefined;
    for (0..8) |i| {
        const a: f64 = @floatFromInt(i);
        const b: f64 = @floatFromInt(i % 2);
        try ds.appendRow(&.{ .{ .num = a }, .{ .num = b }, .{ .num = y[i] }, .{ .num = freq[i] }, .{ .num = weights[i] } });
        x[4 * i ..][0..4].* = .{ 1, a, a, b };
        fw[i] = freq[i] * weights[i];
    }
    var resident = try reg.fit(t.allocator, &x, &y, 8, 4, &fw);
    defer resident.deinit(t.allocator);
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{
        .columns = &.{ 0, 1, 2, 3, 4 },
        .roles = .{ .frequency = 3, .weight = 4 },
        .max_batch = 3,
    });
    defer input.deinit();
    var rows = try design.Reader.open(&budget, &input, .{ .response = 2, .numeric = &.{ 0, 0, 1 } });
    defer rows.deinit();
    var result = try design.leastSquares(&rows);
    defer result.deinit();
    try t.expectEqual(16, result.n);
    try t.expectEqual(3, result.rank);
    try t.expectEqualSlices(bool, &.{ false, false, true, false }, result.aliased);
    for (result.beta, resident.coefficients, [_]f64{ 2132807.0 / 1026150.0, 245089.0 / 82092.0, 0, -3802639.0 / 2052300.0 }) |b, original, exact| {
        try t.expectApproxEqAbs(exact, b, 1e-12);
        try t.expectApproxEqAbs(original, b, 1e-12);
    }
    try t.expectApproxEqAbs(@as(f64, 1639919.0 / 2565375.0), result.criterion.sse, 1e-12);
    try t.expectApproxEqAbs(resident.sse, result.criterion.sse, 1e-12);
    try t.expectError(error.NotConverged, design.poissonLog(&rows, 1));
    var log = try design.poissonLog(&rows, 100);
    defer log.deinit();
    try t.expectEqualSlices(bool, result.aliased, log.aliased);
    try t.expectEqual(3, log.rank);
}

test "streamed foundation: matrix rejection leaves input untouched, model errors release all allocations" {
    const ds = try Dataset.createOwned(t.allocator, "fit");
    defer ds.deinit();
    _ = try ds.addColumn("x", .num);
    _ = try ds.addColumn("y", .num);
    _ = try ds.addColumn("zero", .num);
    _ = try ds.addColumn("missing", .num);
    try ds.appendRow(&.{ .{ .num = 1 }, .{ .num = -1 }, .{ .num = 0 }, Value.missing });
    try ds.appendRow(&.{ .{ .num = 2 }, .{ .num = 0 }, .{ .num = 0 }, Value.missing });
    var budget = Budget{ .parent = t.allocator, .limit = 32 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var input = try stream.Reader.open(&budget, .{ .memory = ds }, .{ .columns = &.{ 0, 1, 2, 3 } });
    defer input.deinit();
    const wide = [_]usize{0} ** 100;
    var many = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &wide });
    defer many.deinit();
    try t.expectEqual(1, (try input.next()).?.source_number);
    const before = budget.used;
    try t.expectError(error.OutOfMemory, design.leastSquares(&many));
    try t.expectError(error.OutOfMemory, design.poissonLog(&many, 100));
    try t.expectEqual(before, budget.used);
    try t.expectEqual(2, (try input.next()).?.source_number);
    var rows = try design.Reader.open(&budget, &input, .{ .response = 1, .numeric = &.{0} });
    defer rows.deinit();
    try t.expectError(error.NegativeResponse, design.poissonLog(&rows, 100));
    rows.plan.response = 2;
    try t.expectError(error.InvalidStart, design.poissonLog(&rows, 100));
    rows.plan.response = 3;
    try t.expectError(error.NoObservations, design.leastSquares(&rows));
}

test "streamed foundation: counts remain separate from analytic weights and large offsets" {
    const ct = @import("../engine/column_table.zig");
    var moments = stream.aggregate.Moments{};
    var bytes: [24]u8 = undefined;
    for ([_][3]f64{
        .{ 1e12 + 1, 2, 3 },
        .{ 1e12 + 4, 1, 2 },
        .{ 1e12 - 3, 1, 0 },
        .{ Value.specialMissing('Z').num, 3, 2 },
    }) |row| {
        for (row, 0..) |x, i| ct.writeF64(bytes[i * 8 ..], x);
        try moments.updatePacked(&bytes);
    }
    try t.expectEqual(4, moments.valid.n);
    try t.expectEqual(8, moments.valid.sumw);
    try t.expectEqual(3, moments.nmiss);
    try t.expectEqual(1e12 + 1.75, moments.mean);
    try t.expectEqual(13.5, moments.css);
    try t.expectEqual(1e12 - 3, moments.min);
    try t.expectEqual(1e12 + 4, moments.max);
}
