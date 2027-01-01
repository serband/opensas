//! Resolve whole effects in design order without expanding CLASS levels.
const std = @import("std");
const rows = @import("design_rows.zig");

pub const Term = struct {
    numeric: []const usize,
    classes: []const rows.Effect,
    start: usize,
    width: usize,
};

pub fn get(plan: rows.Plan, blocks: []const rows.Block, i: usize) Term {
    const origin: usize = @intFromBool(plan.intercept);
    if (i < plan.numeric.len)
        return .{ .numeric = plan.numeric[i .. i + 1], .classes = &.{}, .start = origin + i, .width = 1 };
    const j = i - plan.numeric.len;
    if (j < plan.classes.len) {
        var start = origin + plan.numeric.len;
        for (plan.classes[0..j]) |c| start += c.width();
        return .{ .numeric = &.{}, .classes = plan.classes[j .. j + 1], .start = start, .width = plan.classes[j].width() };
    }
    const k = j - plan.classes.len;
    return .{ .numeric = plan.interactions[k].numeric, .classes = plan.interactions[k].classes, .start = blocks[k].start, .width = blocks[k].width };
}

pub fn count(plan: rows.Plan) usize {
    return plan.numeric.len + plan.classes.len + plan.interactions.len;
}

fn coversNumeric(big: []const usize, small: []const usize) bool {
    for (small, 0..) |slot, i| {
        var needed: usize = 0;
        for (small[0 .. i + 1]) |s| needed += @as(usize, @intFromBool(s == slot));
        var have: usize = 0;
        for (big) |b| have += @as(usize, @intFromBool(b == slot));
        if (have < needed) return false;
    }
    return true;
}

fn coversClasses(big: []const rows.Effect, small: []const rows.Effect) bool {
    for (small, 0..) |c, i| {
        const col = c.store.options.column;
        var needed: usize = 0;
        for (small[0 .. i + 1]) |s| needed += @as(usize, @intFromBool(s.store.options.column == col));
        var have: usize = 0;
        for (big) |b| have += @as(usize, @intFromBool(b.store.options.column == col));
        if (have < needed) return false;
    }
    return true;
}

// MODEL containment for Type II/III requires the same continuous
// factors, including multiplicity. Strong selection hierarchy also
// treats lower powers and main effects as parents.
pub fn containsForTest(big: Term, small: Term) bool {
    return big.numeric.len == small.numeric.len and contains(big, small);
}

pub fn contains(big: Term, small: Term) bool {
    if (!coversNumeric(big.numeric, small.numeric) or !coversClasses(big.classes, small.classes)) return false;
    return big.numeric.len + big.classes.len > small.numeric.len + small.classes.len;
}

pub fn legal(plan: rows.Plan, blocks: []const rows.Block, active: []const bool, i: usize) bool {
    const n = count(plan);
    if (i >= n or active.len < n) return false;
    const target = get(plan, blocks, i);
    if (active[i]) {
        for (0..n) |j| if (j != i and active[j] and contains(get(plan, blocks, j), target)) return false;
        return true;
    }
    for (0..n) |j| if (j != i and contains(target, get(plan, blocks, j)) and !active[j]) return false;
    return true;
}

test "model effects numeric repeated powers and hierarchy" {
    const plan = rows.Plan{
        .response = 0,
        .numeric = &.{1},
        .interactions = &.{
            .{ .numeric = &.{ 1, 1 } },
            .{ .numeric = &.{ 1, 1, 1 } },
            .{ .numeric = &.{ 1, 2 } },
        },
    };
    const blocks = [_]rows.Block{
        .{ .start = 2, .width = 1 },
        .{ .start = 3, .width = 1 },
        .{ .start = 4, .width = 1 },
    };
    try std.testing.expectEqual(@as(usize, 4), count(plan));
    const x = get(plan, &blocks, 0);
    const x2 = get(plan, &blocks, 1);
    const x3 = get(plan, &blocks, 2);
    const xy = get(plan, &blocks, 3);
    try std.testing.expectEqual(@as(usize, 1), x.start);
    try std.testing.expectEqual(@as(usize, 3), x3.start);
    try std.testing.expect(contains(x2, x));
    try std.testing.expect(!containsForTest(x2, x));
    try std.testing.expect(contains(x3, x2));
    try std.testing.expect(contains(xy, x));
    try std.testing.expect(!contains(x, x2));
    try std.testing.expect(!contains(x2, x2));
    try std.testing.expect(!contains(xy, x2));
    const only_x = [_]bool{ true, false, false, false };
    try std.testing.expect(legal(plan, &blocks, &only_x, 1));
    try std.testing.expect(!legal(plan, &blocks, &only_x, 2));
    const x_x2 = [_]bool{ true, true, false, false };
    try std.testing.expect(legal(plan, &blocks, &x_x2, 2));
    try std.testing.expect(!legal(plan, &blocks, &x_x2, 0));
    const three = [_]bool{ true, true, true, false };
    try std.testing.expect(legal(plan, &blocks, &three, 3));
}

/// Original sorted CLASS ranks for a coded column, including any
/// omitted references in the rank numbering.
pub fn ranks(plan: rows.Plan, blocks: []rows.Block, i: usize, offset: usize, dest: []usize) !void {
    const main = plan.numeric.len + plan.classes.len;
    if (i >= main) return blocks[i - main].ranks(plan.interactions[i - main], offset, dest);
    if (i < plan.numeric.len) return;
    const c = plan.classes[i - plan.numeric.len];
    dest[0] = offset;
    if (c.reference) |ref| if (offset >= ref) {
        dest[0] += 1;
    };
}
