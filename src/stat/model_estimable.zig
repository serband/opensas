//! Type III estimable functions for incomplete crossed designs.
//! Start with the estimable row space stored by the fit. Zero all
//! blocks except the effect and those containing it. The test space
//! is the orthogonal complement, in full GLM coding, of rows which
//! also have zero coefficients on the requested effect.
const std = @import("std");
const design = @import("design_reader.zig");
const Encoder = @import("design_rows.zig").Encoder;
const terms = @import("model_terms.zig");
const reg = @import("reg_fit.zig");
const Test = @import("model_comparison.zig").Test;

const Space = struct {
    data: []f64,
    width: usize,
    rank: usize,

    fn row(self: Space, i: usize) []f64 {
        return self.data[i * self.width ..][0..self.width];
    }

    // R is column normalized. Givens rotations isolate the restriction
    // without a normal matrix. All rows after the pivot satisfy it.
    fn restrict(self: Space, first: usize, col: usize) usize {
        if (first == self.rank) return first;
        const top = self.row(first);
        for (first + 1..self.rank) |k| {
            const below = self.row(k);
            if (below[col] == 0) continue;
            const len = std.math.hypot(top[col], below[col]);
            const c = top[col] / len;
            const s = below[col] / len;
            for (top, below) |*x, *y| {
                const old = x.*;
                x.* = c * old + s * y.*;
                y.* = c * y.* - s * old;
            }
            below[col] = 0;
        }
        if (@abs(top[col]) > 1e-10) return first + 1;
        top[col] = 0;
        return first;
    }
};

const Column = struct {
    effect: terms.Term,
    ranks: []usize,

    fn level(self: Column, c: design.Effect) ?usize {
        for (self.effect.classes, self.ranks) |other, r| if (other.store == c.store) return r;
        return null;
    }
};

fn subset(small: terms.Term, big: terms.Term) bool {
    if (small.classes.len > big.classes.len) return false;
    for (small.classes) |c| {
        for (big.classes) |b| {
            if (c.store == b.store) break;
        } else return false;
    }
    return true;
}

// An omitted coordinate is its parent minus the sum of retained
// coordinates. In an expanded block a retained level i therefore
// contributes e_i - e_ref, an absent factor contributes e_ref. Their
// tensor inner product can be computed without enumerating empty cells.
fn entry(block: terms.Term, x: Column, y: Column) f64 {
    if (!subset(x.effect, block) or !subset(y.effect, block)) return 0;
    var value: f64 = 1;
    for (block.classes) |c| {
        const left = x.level(c);
        const right = y.level(c);
        if (c.reference == null) {
            if (left == null or left != right) return 0;
        } else if (left != null and right != null) {
            if (left == right) value *= 2;
        } else if (left != right) value = -value;
    }
    return value;
}

fn checkParents(block: terms.Term, allowed: []const terms.Term, target: terms.Term) !void {
    for (block.classes) |c| {
        if (c.reference == null) continue;
        for (target.classes) |fixed| {
            if (c.store == fixed.store) break;
        } else {
            for (allowed) |parent| {
                if (parent.classes.len + 1 != block.classes.len or !subset(parent, block)) continue;
                for (parent.classes) |f| {
                    if (c.store == f.store) break;
                } else break;
            } else return error.NonEstimable;
        }
    }
}

// Apply Gram-Schmidt to the containing-only rows in the expanded
// metric, then remove their span from the target rows. The scratch
// vector stores Mq, with q normalized in M. Working space depends on
// coded columns and rank, never the Cartesian product or row count.
fn orthogonalize(a: std.mem.Allocator, space: Space, start: usize, stop: usize, enc: Encoder, allowed: []const terms.Term, target: terms.Term) !void {
    if (stop == space.rank) return;
    const p = space.width;
    const columns = try a.alloc(?Column, p);
    defer a.free(columns);
    @memset(columns, null);
    var size: usize = 0;
    for (allowed) |term| size = try std.math.add(usize, size, try std.math.mul(usize, term.width, term.classes.len));
    const labels = try a.alloc(usize, size);
    defer a.free(labels);
    var pos: usize = 0;
    for (allowed) |term| {
        try checkParents(term, allowed, target);
        if (term.width == 0) continue;
        const index = for (0..terms.count(enc.plan)) |idx| {
            const t = terms.get(enc.plan, enc.blocks, idx);
            if (t.start == term.start and t.width > 0) break idx;
        } else return error.SchemaMismatch;
        for (0..term.width) |j| {
            const ids = labels[pos..][0..term.classes.len];
            pos += ids.len;
            try terms.ranks(enc.plan, enc.blocks, index, j, ids);
            columns[term.start + j] = .{ .effect = term, .ranks = ids };
        }
    }
    const d = try a.alloc(f64, p);
    defer a.free(d);
    for (stop..space.rank) |i| {
        const v = space.row(i);
        for (columns, d) |col, *value| {
            value.* = 0;
            const x = col orelse continue;
            var sum: reg.Sum = .{};
            for (columns, v) |other, coef| {
                if (coef == 0) continue;
                const y = other orelse continue;
                for (allowed) |block| sum.add(coef * entry(block, x, y));
            }
            value.* = sum.total();
        }
        const norm = @sqrt(reg.dot(v, d));
        if (!(norm > 0) or !std.math.isFinite(norm)) return error.Singular;
        for (v, d) |*x, *y| {
            x.* /= norm;
            y.* /= norm;
        }
        for (start..space.rank) |j| {
            if (j >= stop and j <= i) continue;
            const row = space.row(j);
            for (0..2) |_| {
                const alpha = reg.dot(row, d);
                for (row, v) |*x, y| x.* -= alpha * y;
            }
        }
    }
}

pub fn testEffect(enc: Encoder, fit: *const design.Fit, index: usize) !Test {
    const a = fit.a;
    const p = fit.beta.len;
    const target = terms.get(enc.plan, enc.blocks, index);
    var inf = try fit.inference(0.05);
    defer inf.deinit();
    const n = terms.count(enc.plan);
    var allowed: std.ArrayList(terms.Term) = .empty;
    defer allowed.deinit(a);
    const space = Space{ .data = try a.alloc(f64, try std.math.mul(usize, fit.rank, p)), .width = p, .rank = fit.rank };
    defer a.free(space.data);
    const scales: ?[]const f64 = switch (fit.factor.?) {
        .qr => |qr| blk: {
            @memcpy(space.data, qr.r);
            break :blk qr.scales;
        },
        .sparse => |info| blk: {
            if (fit.rank + info.dependencies.len != p) return error.NonEstimable;
            @memset(space.data, 0);
            if (fit.rank != p) {
                const position = try a.alloc(usize, p);
                defer a.free(position);
                var k: usize = 0;
                for (fit.aliased, 0..) |alias, i| {
                    if (alias) continue;
                    position[i] = k;
                    space.row(k)[i] = 1;
                    k += 1;
                }
                for (info.dependencies) |d| {
                    for (d.coefficients.items) |coef| space.row(position[coef.column])[d.column] = coef.value;
                }
                break :blk info.scales;
            }
            for (0..p) |i| space.row(i)[i] = 1;
            break :blk null;
        },
    };
    var start: usize = if (enc.plan.intercept) space.restrict(0, 0) else 0;
    for (0..n) |k| {
        const term = terms.get(enc.plan, enc.blocks, k);
        if (k == index or terms.containsForTest(term, target)) {
            for (allowed.items) |prior| for (prior.classes) |left| {
                for (term.classes) |right| {
                    if (left.store.options.column == right.store.options.column and (left.store != right.store or left.reference != right.reference)) return error.SchemaMismatch;
                }
            };
            try allowed.append(a, term);
        } else {
            for (term.start..term.start + term.width) |j| start = space.restrict(start, j);
        }
    }
    var stop = start;
    for (target.start..target.start + target.width) |j| stop = space.restrict(stop, j);
    const df = stop - start;
    if (df == 0) return .{ .df = 0, .residual_df = inf.tests.df, .ss = if (inf.tests.df != null) 0 else null, .statistic = null, .p_value = null };
    if (scales) |s| {
        for (start..space.rank) |i| {
            for (space.row(i), s) |*v, scale| v.* *= scale;
        }
    }
    try orthogonalize(a, space, start, stop, enc, allowed.items, target);
    const zeros = try a.alloc(f64, df);
    defer a.free(zeros);
    @memset(zeros, 0);
    const result = try inf.joint(space.data[start * p .. stop * p], zeros);
    return .{ .df = result.df, .residual_df = result.residual_df, .statistic = result.statistic, .p_value = result.p_value, .ss = if (result.residual_df != null) result.statistic * @as(f64, @floatFromInt(result.df)) * fit.dispersion else null };
}
