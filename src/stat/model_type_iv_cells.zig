//! Ordered Type IV hypotheses for saturated CLASS models. The fitted
//! cell means are independent coordinates even if model columns alias.
//! Never enumerate the full product or replay training observations.
const std = @import("std");
const design = @import("design_reader.zig");
const Encoder = @import("design_rows.zig").Encoder;
const terms = @import("model_terms.zig");
const margins = @import("model_margins.zig");
const Test = @import("model_comparison.zig").Test;

const Mask = u3;
const Key = [3]usize;
const tol = 1e-10;

fn bit(i: usize) Mask {
    return @as(Mask, 1) << @intCast(i);
}

const Layout = struct {
    factors: [3]design.Effect = undefined,
    count: usize = 0,
    masks: [7]Mask = undefined,
    all: Mask = 0,
    nested: bool = false,

    fn position(self: *const Layout, c: design.Effect) ?usize {
        for (self.factors[0..self.count], 0..) |f, i| if (f.store == c.store) return i;
        return null;
    }

    fn init(enc: Encoder) !Layout {
        const n = terms.count(enc.plan);
        if (n > 7 or !enc.plan.intercept or enc.plan.numeric.len != 0) return error.UnsupportedTypeIV;
        var layout: Layout = .{};
        var seen = [_]bool{false} ** 8;
        for (0..n) |i| {
            const t = terms.get(enc.plan, enc.blocks, i);
            if (t.numeric.len != 0) return error.UnsupportedTypeIV;
            var mask: Mask = 0;
            for (t.classes) |c| {
                const j = layout.position(c) orelse blk: {
                    if (layout.count == 3) return error.UnsupportedTypeIV;
                    const next = layout.count;
                    layout.factors[next] = c;
                    layout.count += 1;
                    break :blk next;
                };
                if (layout.factors[j].reference != c.reference) return error.SchemaMismatch;
                mask |= bit(j);
            }
            if (seen[mask]) return error.UnsupportedTypeIV;
            seen[mask] = true;
            layout.masks[i] = mask;
            layout.all |= mask;
        }
        if (!seen[layout.all]) return error.UnsupportedTypeIV;
        if (n == layout.all) return layout;

        // Full-coded A B(A), A B(A) C(AB), or A B(A) C AC BC(A).
        // A nested factor has no standalone main effect.
        const chain = n == layout.count and seen[1] and seen[3];
        const partial = n == 5 and seen[1] and seen[2] and seen[3] and (seen[5] or seen[6]);
        if (!chain and !partial) return error.UnsupportedTypeIV;
        for (layout.factors[0..layout.count]) |c| if (c.reference != null) return error.UnsupportedTypeIV;
        layout.nested = true;
        return layout;
    }
};

const Cell = struct {
    levels: Key = @splat(0),
    // One active column at most for each effect, plus the intercept.
    columns: [8]usize = undefined,
    used: usize = 0,

    fn key(self: *const Cell, mask: Mask) Key {
        var result = self.levels;
        for (&result, 0..) |*value, i| if (mask & bit(i) == 0) {
            value.* = 0;
        };
        return result;
    }
};

// Every observed cell has one identifying column. For a cell containing
// reference levels it is the lower-order column after dropping exactly
// those factors (the intercept if all are references). Some such columns
// exist even when the reference cell is absent. Check those against QR.
fn recover(table: *margins.Margins, layout: *const Layout, cells: []Cell) !void {
    const enc = table.encoder;
    var count: usize = 0;
    blocks: for (0..terms.count(enc.plan) + 1) |b| {
        const mask = if (b == 0) 0 else layout.masks[b - 1];
        var base: Cell = .{};
        for (layout.factors[0..layout.count], 0..) |f, j| {
            if (mask & bit(j) == 0) base.levels[j] = f.reference orelse continue :blocks;
        }
        const width = if (b == 0) 1 else terms.get(enc.plan, enc.blocks, b - 1).width;
        for (0..width) |off| {
            var cell = base;
            if (b != 0) {
                const factors = terms.get(enc.plan, enc.blocks, b - 1).classes;
                var ranks: Key = undefined;
                try terms.ranks(enc.plan, enc.blocks, b - 1, off, ranks[0..factors.len]);
                for (factors, 0..) |c, j| cell.levels[layout.position(c).?] = ranks[j];
            }
            var fixed: [3]margins.Level = undefined;
            for (layout.factors[0..layout.count], 0..) |f, i| {
                fixed[i] = .{ .column = f.store.options.column, .rank = cell.levels[i] };
            }
            try table.coefficients(fixed[0..layout.count], table.work);
            for (table.work, 0..) |v, j| {
                if (v == 0) continue;
                if (v != 1 or cell.used == cell.columns.len) return error.SchemaMismatch;
                cell.columns[cell.used] = j;
                cell.used += 1;
            }
            if (mask != layout.all) {
                _ = table.inf.fit.factor.?.project(table.work, false) catch |err| switch (err) {
                    error.NonEstimable => continue,
                    else => return err,
                };
            }
            if (count >= cells.len) return error.NonEstimable;
            cells[count] = cell;
            count += 1;
        }
    }
    if (count != cells.len) return error.NonEstimable;
}

const Partition = struct {
    cells: []const Cell,
    order: []usize,
    mask: Mask,
    offset: usize = 0,

    fn less(self: Partition, l: usize, r: usize) bool {
        const x = self.cells[l].key(self.mask);
        const y = self.cells[r].key(self.mask);
        return std.mem.order(usize, &x, &y) == .lt;
    }

    fn init(cells: []const Cell, order: []usize, mask: Mask) Partition {
        const part = Partition{ .cells = cells, .order = order, .mask = mask };
        for (order, 0..) |*v, i| v.* = i;
        std.mem.sort(usize, order, part, less);
        return part;
    }

    fn next(self: *Partition) ?[]const usize {
        const start = self.offset;
        if (start == self.order.len) return null;
        const first = self.cells[self.order[start]].key(self.mask);
        while (self.offset < self.order.len) : (self.offset += 1) {
            const key = self.cells[self.order[self.offset]].key(self.mask);
            if (!std.mem.eql(usize, &key, &first)) break;
        }
        return self.order[start..self.offset];
    }
};

const Space = struct {
    cells: []const Cell,
    data: []f64,
    order: []usize,
    scratch: []f64,

    fn row(self: Space, i: usize) []f64 {
        return self.data[i * self.cells.len ..][0..self.cells.len];
    }

    // Reduce columns in CLASS order. Pivoting exchanges rows only, so
    // free coefficients are independent of QR pivots and reference coding.
    fn reduce(self: Space, mask: Mask, skip: usize, first: usize) usize {
        var groups = Partition.init(self.cells, self.order, mask);
        var k = first;
        while (groups.next()) |members| {
            if (k == self.cells.len) break;
            var pivot = k;
            for (skip..self.cells.len) |i| {
                var sum: f64 = 0;
                const v = self.row(i);
                for (members) |j| sum += v[j];
                self.scratch[i] = sum;
                if (i > k and @abs(sum) > @abs(self.scratch[pivot])) pivot = i;
            }
            const scale = self.scratch[pivot];
            if (@abs(scale) <= tol) continue;
            if (pivot != k) {
                for (self.row(k), self.row(pivot)) |*x, *y| std.mem.swap(f64, x, y);
                self.scratch[pivot] = self.scratch[k];
            }
            const top = self.row(k);
            for (top) |*v| v.* /= scale;
            for (skip..self.cells.len) |i| {
                if (i == k or @abs(self.scratch[i]) <= tol) continue;
                for (self.row(i), top) |*v, x| v.* -= self.scratch[i] * x;
            }
            k += 1;
        }
        return k;
    }

    // First remove effects that must be zero. Pivot the target before
    // its containing effects to identify the ordered free coefficients.
    fn hypotheses(self: Space, masks: []const Mask, target: Mask) !struct { usize, usize } {
        var start = self.reduce(0, 0, 0);
        for (masks) |mask| {
            if (mask & target != target) start = self.reduce(mask, start, start);
        }
        const end = self.reduce(target, start, start);
        var k = end;
        for (masks) |mask| {
            if (mask != target and mask & target == target) k = self.reduce(mask, start, k);
        }
        if (k != self.cells.len) return error.NonEstimable;
        return .{ start, end };
    }

    // For each free coefficient use only nuisance slices shared by all
    // participating levels. With no such slice, the ordered reduction
    // already supplies the estimable bridge through intermediate levels.
    fn distribute(self: Space, weights: []f64, target: Mask, layout: *const Layout) bool {
        var groups = Partition.init(self.cells, self.order, target);
        var active: usize = 0;
        var available: usize = 0;
        while (groups.next()) |members| {
            var sum: f64 = 0;
            for (members) |i| sum += weights[i];
            if (@abs(sum) > tol) {
                active += 1;
                available += members.len;
            } else sum = 0;
            if (layout.nested) sum /= @floatFromInt(members.len);
            for (members) |i| self.scratch[i] = sum;
        }
        if (layout.nested) {
            @memcpy(weights, self.scratch);
            return false;
        }
        var slices = Partition.init(self.cells, self.order, layout.all ^ target);
        var shared: usize = 0;
        while (slices.next()) |members| {
            var present: usize = 0;
            for (members) |i| present += @intFromBool(self.scratch[i] != 0);
            if (present == active) {
                shared += 1;
            } else {
                for (members) |i| self.scratch[i] = 0;
            }
        }
        if (shared > 0) {
            for (weights, self.scratch) |*v, x| v.* = x / @as(f64, @floatFromInt(shared));
        }
        return shared * active != available;
    }
};

pub fn testEffect(enc: Encoder, fit: *const design.Fit, index: usize) !Test {
    const layout = try Layout.init(enc);
    const a = fit.a;
    var table = try margins.Margins.fromSettings(enc, fit, &.{}, 0.05);
    defer table.deinit();
    const n = fit.rank;
    const p = fit.beta.len;
    const cells = try a.alloc(Cell, n);
    defer a.free(cells);
    try recover(&table, &layout, cells);
    const data = try a.alloc(f64, try std.math.mul(usize, n, n));
    defer a.free(data);
    @memset(data, 0);
    const order = try a.alloc(usize, n);
    defer a.free(order);
    const scratch = try a.alloc(f64, n);
    defer a.free(scratch);
    const space = Space{ .cells = cells, .data = data, .order = order, .scratch = scratch };
    for (0..n) |i| space.row(i)[i] = 1;

    const masks = layout.masks[0..terms.count(enc.plan)];
    const target = masks[index];
    const start, const end = try space.hypotheses(masks, target);
    const df = end - start;
    if (df == 0) return .{ .df = 0, .residual_df = table.inf.tests.df, .ss = 0, .p_value = null, .statistic = null };

    const contrasts = try a.alloc(f64, try std.math.mul(usize, p, df));
    defer a.free(contrasts);
    @memset(contrasts, 0);
    var non_unique = false;
    for (start..end, 0..) |i, j| {
        const weights = space.row(i);
        if (space.distribute(weights, target, &layout) and end < n) non_unique = true;
        const l = contrasts[j * p ..][0..p];
        for (weights, cells) |w, cell| {
            for (cell.columns[0..cell.used]) |col| l[col] += w;
        }
        // Reject a nested allocation if it would change a nuisance
        // effect, for instance when only some subgroups are crossed.
        if (@abs(l[0]) > tol) return error.NonEstimable;
        // Restore structural zeros exactly after fractional cell sums.
        // A spurious leading coefficient changes alias checks in QR.
        l[0] = 0;
        for (masks, 0..) |mask, m| {
            if (mask & target == target) continue;
            const term = terms.get(enc.plan, enc.blocks, m);
            for (l[term.start..][0..term.width]) |*v| {
                if (@abs(v.*) > tol) return error.UnsupportedTypeIV;
                v.* = 0;
            }
        }
    }
    @memset(scratch[0..df], 0);
    const result = try table.inf.joint(contrasts, scratch[0..df]);
    if (result.df != df) return error.NonEstimable;
    return .{
        .df = df,
        .residual_df = result.residual_df,
        .statistic = result.statistic,
        .p_value = result.p_value,
        .ss = result.statistic * @as(f64, @floatFromInt(df)) * fit.dispersion,
        .non_unique = non_unique,
    };
}

test "Type IV SAS E4 coefficients for A, AB without common support and ABC" {
    // Case 25 of stream_type_iv_extended.sas, in ascending ABC order.
    // Compare individual free coefficients, not just the joint test.
    var cells: [16]Cell = undefined;
    var n: usize = 0;
    for (1..4) |a| {
        for (1..4) |b| {
            for (1..3) |c| {
                if ((a == 1 and b == 1 and c == 2) or (a == 3 and b == 3 and c == 1)) continue;
                cells[n] = .{ .levels = .{ a, b, c } };
                n += 1;
            }
        }
    }
    const masks = [_]Mask{ 1, 2, 4, 3, 5, 6, 7 };
    const layout = Layout{ .count = 3, .masks = masks, .all = 7 };
    const rows = [_][16]f64{
        .{ 0.25, 0.25, 0.25, 0, 0.25, 0, 0, 0, 0, 0, 0, -0.25, 0, -0.25, -0.25, -0.25 }, // L2
        .{ 1, 0, 0, -1, 0, 0, 0, -1, 1, 1, -1, -1, 0, 1, -1, 1 }, // L10
        .{ 0, 1, -1, -1, 1, 0, 0, -1, 1, 1, -1, 0, 0, 0, 0, 0 }, // L32
    };
    for ([_]Mask{ 1, 3, 7 }, rows) |target, expected| {
        var data: [16 * 16]f64 = @splat(0);
        var order: [16]usize = undefined;
        var scratch: [16]f64 = undefined;
        const space = Space{ .cells = &cells, .data = &data, .order = &order, .scratch = &scratch };
        for (0..n) |i| space.row(i)[i] = 1;
        const start, _ = try space.hypotheses(&masks, target);
        const w = space.row(start);
        _ = space.distribute(w, target, &layout);
        try std.testing.expectEqualSlices(f64, &expected, w);
    }
}
