//! Type IV in a saturated two-way CLASS model with empty cells.
//! Keep one entry per fitted cell. Coding a reference level can remove an
//! entire row and column from the interaction index without removing data.
const std = @import("std");
const Encoder = @import("design_rows.zig").Encoder;
const design = @import("design_reader.zig");
const terms = @import("model_terms.zig");
const margins = @import("model_margins.zig");
const Test = @import("model_comparison.zig").Test;

const Cell = struct {
    group: usize,
    other: usize,
    column: ?usize,

    fn less(_: void, x: Cell, y: Cell) bool {
        if (x.group != y.group) return x.group < y.group;
        return x.other < y.other;
    }
};

fn observed(enc: Encoder, fit: *const design.Fit, index: usize, cells: []Cell) !void {
    const group = enc.plan.classes[index];
    const other = enc.plan.classes[1 - index];
    const cross = enc.plan.interactions[0].classes;
    if (cross.len != 2) return error.UnsupportedTypeIV;
    const first: usize = @intFromBool(cross[0].store != group.store);
    if (cross[first].store != group.store or cross[1 - first].store != other.store or
        cross[first].reference != group.reference or cross[1 - first].reference != other.reference)
        return error.SchemaMismatch;

    const block = enc.blocks[0];
    if (block.width > cells.len) return error.NonEstimable;
    for (cells[0..block.width], 0..) |*cell, off| {
        var ranks: [2]usize = undefined;
        try terms.ranks(enc.plan, enc.blocks, 2, off, &ranks);
        cell.* = .{ .group = ranks[first], .other = ranks[1 - first], .column = block.start + off };
    }

    // Only the reference stripes need a row-space membership check.
    // A cell mean is estimable exactly when the cell was observed.
    var n = block.width;
    if (n == cells.len) return;
    var table = try margins.Margins.fromSettings(enc, fit, &.{}, 0.05);
    defer table.deinit();
    for (0..group.store.count) |i| {
        const whole = group.reference == i;
        const start = if (whole) 0 else other.reference orelse continue;
        for (start..if (whole) other.store.count else start + 1) |j| {
            try table.coefficients(&.{
                .{ .column = group.store.options.column, .rank = i },
                .{ .column = other.store.options.column, .rank = j },
            }, table.work);
            _ = fit.factor.?.project(table.work, false) catch |err| switch (err) {
                error.NonEstimable => continue,
                else => return err,
            };
            if (n == cells.len) return error.SchemaMismatch;
            cells[n] = .{ .group = i, .other = j, .column = null };
            n += 1;
        }
    }
    if (n != cells.len) return error.NonEstimable;
}

const Pair = struct { left: usize, right: usize };
const Group = struct {
    parent: usize,
    start: usize = 0,
    end: usize = 0,
    link: ?Pair = null,
    // Component totals, held on the highest ordered level.
    levels: usize = 0,
    columns: usize = 0,
    edges: usize = 0,

    fn root(groups: []Group, i: usize) usize {
        var j = i;
        while (groups[j].parent != j) {
            groups[j].parent = groups[groups[j].parent].parent;
            j = groups[j].parent;
        }
        return j;
    }
};

/// The interaction coordinates are differences of cell indicators.
/// Intercept and other-factor terms cancel. Multiplying a row by the
/// number of shared cells leaves its joint test unchanged.
fn difference(enc: Encoder, index: usize, groups: []const Group, cells: []const Cell, pair: Pair, row: []f64) !void {
    const left = groups[pair.left];
    const right = groups[pair.right];
    var i = left.start;
    var j = right.start;
    var shared: usize = 0;
    while (i < left.end and j < right.end) {
        const x = cells[i];
        const y = cells[j];
        if (x.other == y.other) {
            if (x.column) |col| row[col] += 1;
            if (y.column) |col| row[col] -= 1;
            shared += 1;
        }
        if (x.other <= y.other) i += 1;
        if (x.other >= y.other) j += 1;
    }
    // A bridge into a cyclic component with no common anchor needs
    // another construction. Never substitute Type III for this case.
    if (shared == 0) return error.UnsupportedTypeIV;
    const main = terms.get(enc.plan, enc.blocks, index);
    const ref = main.classes[0].reference;
    for ([_]usize{ pair.left, pair.right }, [_]f64{ 1, -1 }) |level, sign| {
        if (ref == level) continue;
        const offset = if (ref != null and ref.? < level) level - 1 else level;
        row[main.start + offset] = sign * @as(f64, @floatFromInt(shared));
    }
}

pub fn twoWay(enc: Encoder, fit: *const design.Fit, index: usize) !Test {
    const a = fit.a;
    var inf = try fit.inference(0.05);
    defer inf.deinit();
    const cells = try a.alloc(Cell, fit.rank);
    defer a.free(cells);
    try observed(enc, fit, index, cells);
    std.mem.sort(Cell, cells, {}, Cell.less);
    const groups = try a.alloc(Group, enc.plan.classes[index].store.count);
    defer a.free(groups);
    for (groups, 0..) |*g, i| g.* = .{ .parent = i };
    const owner = try a.alloc(?usize, enc.plan.classes[1 - index].store.count);
    defer a.free(owner);
    @memset(owner, null);

    // Union levels sharing an observed nuisance level. Every merge
    // contributes a single independent comparison, even in a chain.
    var df: usize = 0;
    for (cells, 0..) |cell, k| {
        const g = &groups[cell.group];
        if (g.end == 0) g.start = k;
        g.end = k + 1;
        if (owner[cell.other]) |prior| {
            const x = Group.root(groups, prior);
            const y = Group.root(groups, cell.group);
            if (x == y) continue;
            const lower = &groups[@min(x, y)];
            lower.parent = @max(x, y);
            lower.link = .{ .left = prior, .right = cell.group };
            df += 1;
        } else owner[cell.other] = cell.group;
    }
    if (df == 0) return .{ .df = 0, .residual_df = inf.tests.df, .ss = 0, .p_value = null, .statistic = null };
    for (groups, 0..) |g, i| {
        if (g.end == 0) continue;
        const component = &groups[Group.root(groups, i)];
        component.levels += 1;
        component.edges += g.end - g.start;
    }
    for (owner) |slot| {
        if (slot) |i| groups[Group.root(groups, i)].columns += 1;
    }

    const p = fit.beta.len;
    const l = try a.alloc(f64, try std.math.mul(usize, df, p));
    defer a.free(l);
    @memset(l, 0);
    const zeros = try a.alloc(f64, df);
    defer a.free(zeros);
    @memset(zeros, 0);
    var non_unique = false;
    var pos: usize = 0;
    for (groups, 0..) |g, i| {
        const link = g.link orelse continue;
        const anchor = Group.root(groups, i);
        const c = groups[anchor];
        // In a tree no interaction degrees of freedom remain and any
        // spanning set gives the same test. Otherwise use SAS level order.
        const tree = c.edges == c.levels + c.columns - 1;
        if (!tree and c.edges < c.levels * c.columns) non_unique = true;
        const pair: Pair = if (tree) link else .{ .left = i, .right = anchor };
        try difference(enc, index, groups, cells, pair, l[pos..][0..p]);
        pos += p;
    }
    const result = try inf.joint(l, zeros);
    return .{
        .df = result.df,
        .residual_df = result.residual_df,
        .statistic = result.statistic,
        .p_value = result.p_value,
        .ss = result.statistic * @as(f64, @floatFromInt(result.df)) * fit.dispersion,
        .non_unique = non_unique,
    };
}
