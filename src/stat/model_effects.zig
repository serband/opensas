//! Whole-effect tests. I and II replay nested designs on the original
//! cohort. III uses equal-cell contrasts when estimable and the full
//! hypothesis space for incomplete designs. IV compares shared cells.
const std = @import("std");
const design = @import("design_reader.zig");
const cmp = @import("model_comparison.zig");
const Model = @import("fitted_model.zig").Model;
const Encoder = @import("design_rows.zig").Encoder;
pub const terms = @import("model_terms.zig");
pub const Test = cmp.Test;
pub const Kind = enum { type_i, type_ii, type_iii, type_iv };

pub fn testEffect(reader: *design.Reader, fit: *const design.Fit, kind: Kind, index: usize) !Test {
    if (fit.design_id != reader.id or reader.width != fit.beta.len or reader.projection != null) return error.SchemaMismatch;
    const n = terms.count(reader.plan);
    if (index >= n) return error.InvalidEffect;
    if (kind == .type_iii) return typeIII(reader.encoder(), fit, index);
    if (kind == .type_iv) return typeIV(reader.encoder(), fit, index);
    const method: Model.Method = if (fit.criterion == .sse) .least_squares else blk: {
        const ll = fit.likelihood orelse return error.LikelihoodUnavailable;
        // A Pearson-scaled quasi-likelihood is not an ML comparison.
        if (!ll.scale_estimated and fit.dispersion != 1) return error.InvalidDispersion;
        break :blk .{ .glm = .{
            .family = fit.family,
            .dispersion = if (ll.scale_estimated) .maximum_likelihood else .unit,
        } };
    };
    const full = try cmp.Snapshot.capture(fit, .genmod);
    const active = try fit.a.alloc(bool, n);
    defer fit.a.free(active);
    const target = terms.get(reader.plan, reader.blocks, index);
    for (active, 0..) |*flag, i| flag.* = switch (kind) {
        .type_i => i < index,
        .type_ii => index != i and !terms.containsForTest(terms.get(reader.plan, reader.blocks, i), target),
        .type_iii, .type_iv => unreachable,
    };
    const width = if (method == .least_squares) reader.width else 0;
    const work = try fit.a.alloc(f64, try std.math.mul(usize, 2, width));
    defer fit.a.free(work);
    const small = try cmp.trial(reader, active, method, .genmod, work[0..width]);
    active[index] = true;
    const complete = std.mem.allEqual(bool, active, true);
    const big = if (complete) full else try cmp.trial(reader, active, method, .genmod, work[width..]);
    return cmp.compare(reader, small, big, full, work[0..width], if (complete) fit.beta else work[width..]);
}

/// Type III and LS-means only require the stored factors and encoding.
pub fn storedTest(model: *Model, index: usize) !Test {
    return typeIII(model.encoding, &model.fit, index);
}

pub fn storedTypeIV(model: *Model, index: usize) !Test {
    return typeIV(model.encoding, &model.fit, index);
}

fn typeIV(enc: Encoder, fit: *const design.Fit, index: usize) !Test {
    const n = terms.count(enc.plan);
    if (index >= n) return error.InvalidEffect;
    if (fit.criterion != .sse) return error.UnsupportedTypeIV;
    const target = terms.get(enc.plan, enc.blocks, index);
    for (0..n) |i| {
        if (terms.containsForTest(terms.get(enc.plan, enc.blocks, i), target)) break;
    } else return typeIII(enc, fit, index);

    // A complete factorial spans one independent column per cell.
    // Full column rank alone cannot establish that under sparse coding.
    const plan = enc.plan;
    if (!plan.intercept or plan.numeric.len != 0 or !try crossed(enc)) return error.UnsupportedTypeIV;
    for (plan.interactions) |term| {
        if (term.numeric.len != 0) return error.UnsupportedTypeIV;
    }
    var cells: usize = 1;
    for (plan.classes) |c| cells = try std.math.mul(usize, cells, c.store.count);
    if (fit.rank == cells) return typeIII(enc, fit, index);
    if (plan.classes.len != 2 or plan.interactions.len != 1 or index > 1) return error.UnsupportedTypeIV;
    return @import("model_type_iv.zig").twoWay(enc, fit, index);
}

fn typeIII(enc: Encoder, fit: *const design.Fit, index: usize) !Test {
    const n = terms.count(enc.plan);
    if (index >= n) return error.InvalidEffect;
    // Without an intercept an isolated CLASS term can test the whole
    // vector of level means. Nesting can also change the tested rank.
    if (!try crossed(enc))
        return @import("model_estimable.zig").testEffect(enc, fit, index);
    return equalCells(enc, fit, index, n) catch |err| switch (err) {
        error.NonEstimable, error.EmptyHypothesis => @import("model_estimable.zig").testEffect(enc, fit, index),
        else => err,
    };
}

// Each CLASS dimension must be marginalizable in the model.
fn crossed(enc: Encoder) !bool {
    var complete = enc.plan.intercept;
    // Recovering a reference indicator requires its marginal column.
    // With NOINT the CLASS main effects must retain all levels.
    if (!enc.plan.intercept) for (enc.plan.classes) |c| {
        if (c.reference != null) return error.NonEstimable;
    };
    for (enc.plan.interactions, 0..) |spec, i| {
        const term = terms.get(enc.plan, enc.blocks, enc.plan.numeric.len + enc.plan.classes.len + i);
        for (spec.classes) |omit| {
            for (0..terms.count(enc.plan)) |j| {
                const parent = terms.get(enc.plan, enc.blocks, j);
                if (parent.classes.len + 1 != term.classes.len or !terms.containsForTest(term, parent)) continue;
                for (parent.classes) |c| {
                    if (c.store == omit.store) break;
                } else break;
            } else {
                if (omit.reference != null) return error.NonEstimable;
                complete = false;
            }
        }
    }
    return complete;
}

fn equalCells(enc: Encoder, fit: *const design.Fit, index: usize, n: usize) !Test {
    const target = terms.get(enc.plan, enc.blocks, index);
    const p = fit.beta.len;
    const a = fit.a;
    // For each target CLASS take a difference against level zero.
    // Tensor products of these differences span the tested interaction.
    var df: usize = 1;
    for (target.classes) |c| df = try std.math.mul(usize, df, c.store.count -| 1);
    if (df == 0) return error.EmptyHypothesis;
    if (df > p) return error.NonEstimable;
    const l = try a.alloc(f64, try std.math.mul(usize, df, p));
    defer a.free(l);
    @memset(l, 0);
    const zeros = try a.alloc(f64, df);
    defer a.free(zeros);
    @memset(zeros, 0);
    for (0..n) |i| {
        const term = terms.get(enc.plan, enc.blocks, i);
        if (i != index and !terms.containsForTest(term, target)) continue;
        // Include *only* terms with the same continuous factors. Thus
        // a group difference is tested at x=0 even with unequal slopes.
        var expected: usize = 1;
        for (term.classes) |c| expected = try std.math.mul(usize, expected, c.width());
        if (expected != term.width) return error.NonEstimable;
        const ranks = try a.alloc(usize, term.classes.len);
        defer a.free(ranks);
        for (0..term.width) |offset| {
            try terms.ranks(enc.plan, enc.blocks, i, offset, ranks);
            for (0..df) |row| {
                var weight: f64 = 1;
                for (term.classes, ranks) |c, rank| {
                    // Use target order even if this containing term has a
                    // different factor order. Average all nuisance levels.
                    var divisor: usize = 1;
                    for (target.classes) |wanted| {
                        if (wanted.store.options.column == c.store.options.column) {
                            if (wanted.store != c.store) return error.SchemaMismatch;
                            const level = 1 + (row / divisor) % (c.store.count - 1);
                            weight *= if (rank == level) @as(f64, 1) else if (rank == 0) @as(f64, -1) else 0;
                            break;
                        }
                        divisor *= wanted.store.count - 1;
                    } else weight /= @floatFromInt(c.store.count);
                }
                l[row * p + term.start + offset] = weight;
            }
        }
    }
    var inference = try fit.inference(0.05);
    defer inference.deinit();
    const result = try inference.joint(l, zeros);
    return .{
        .df = result.df,
        .residual_df = result.residual_df,
        .p_value = result.p_value,
        .statistic = result.statistic,
        .ss = if (result.residual_df != null) result.statistic * @as(f64, @floatFromInt(result.df)) * fit.dispersion else null,
    };
}
