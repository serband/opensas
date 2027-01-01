//! Nested-model partial-F and likelihood-ratio comparison utilities.
const std = @import("std");
const fns = @import("../functions.zig");
const design = @import("design_reader.zig");
const terms = @import("model_terms.zig");
const glm = @import("stream_glm.zig");
const Method = @import("fitted_model.zig").Model.Method;
const logistic = @import("logistic_fit.zig");

pub const Snapshot = struct {
    rank: usize,
    n: f64,
    rows: usize,
    sse: ?f64 = null,
    log_likelihood: ?f64 = null,
    criteria: ?design.likelihood_stats.Criteria = null,

    pub fn capture(fit: *const design.Fit, convention: design.likelihood_stats.Convention) !Snapshot {
        if (fit.firth_penalty != null) return error.InvalidComparison;
        const criteria = if (fit.likelihood != null) try fit.criteria(convention) else null;
        return .{
            .rank = fit.rank,
            .n = fit.n,
            .rows = fit.rows,
            .criteria = criteria,
            .sse = if (fit.criterion == .sse) fit.criterion.sse else null,
            .log_likelihood = if (fit.likelihood) |ll| ll.full else null,
        };
    }
};

pub const Test = struct {
    df: usize,
    residual_df: ?f64,
    statistic: ?f64,
    p_value: ?f64,
    ss: ?f64,
    /// The Type IV construction can depend on the ordering of levels.
    non_unique: bool = false,
};

fn sameData(a: Snapshot, b: Snapshot) bool {
    if (a.rows == 0 or a.rows != b.rows) return false;
    return std.math.isFinite(a.n) and a.n > 0 and a.n == b.n;
}

fn delta(x: f64, scale: f64) !f64 {
    if (!std.math.isFinite(x)) return error.InvalidComparison;
    if (x < 0) {
        if (-x <= 1e-10 * @max(1.0, @abs(scale))) return 0;
        return error.InvalidComparison;
    }
    return x;
}

/// For a small incremental effect, two large residual sums can round to
/// the very same number. Nested least-squares projections give the same
/// statistic as the weighted squared norm of the prediction difference.
/// Replay only in this cancellation-prone case.
pub fn compare(base: *design.Reader, small: Snapshot, big: Snapshot, denominator: Snapshot, left: []const f64, right: []const f64) !Test {
    if (small.sse) |sse| {
        const reduced = big.sse orelse return error.InvalidComparison;
        if (big.rank > small.rank and sse - reduced < 0.001 * sse) {
            if (left.len != base.width or right.len != base.width) return error.SchemaMismatch;
            const Sum = @import("reg_fit.zig").Sum;
            var ss: Sum = .{};
            base.rewind();
            defer base.rewind();
            var count: usize = 0;
            while (try base.nextSparse()) |row| {
                var diff: Sum = .{};
                for (row.entries) |v| diff.add(v.value * (left[v.column] - right[v.column]));
                const d = @sqrt(row.mass()) * diff.total();
                ss.add(d * d);
                count += 1;
            }
            if (count != big.rows) return error.IncompleteRead;
            if (!std.math.isFinite(ss.total())) return error.Overflow;
            return calculate(small, big, denominator, ss.total());
        }
    }
    return calculate(small, big, denominator, null);
}

fn calculate(small: Snapshot, big: Snapshot, denominator: Snapshot, projected: ?f64) !Test {
    if (!sameData(small, big) or big.rank < small.rank) return error.InvalidComparison;
    const df = big.rank - small.rank;
    if (small.sse != null and big.sse != null) {
        if (!sameData(big, denominator)) return error.InvalidComparison;
        const s0 = small.sse.?;
        const s1 = big.sse.?;
        const sd = denominator.sse orelse return error.InvalidComparison;
        if (!std.math.isFinite(s0) or !std.math.isFinite(s1) or !std.math.isFinite(sd) or
            s0 < 0 or s1 < 0 or sd < 0) return error.InvalidComparison;
        const ss = if (df == 0) 0 else projected orelse try delta(s0 - s1, @max(s0, s1));
        const rdf = denominator.n - @as(f64, @floatFromInt(denominator.rank));
        if (rdf < 0) return error.InvalidComparison;
        if (df == 0 or rdf == 0 or sd == 0)
            return .{ .df = df, .residual_df = rdf, .statistic = null, .p_value = null, .ss = ss };
        if (ss == 0) return .{ .df = df, .residual_df = rdf, .statistic = 0, .p_value = 1, .ss = 0 };
        const f = (ss / @as(f64, @floatFromInt(df))) / (sd / rdf);
        if (!std.math.isFinite(f)) return .{ .df = df, .residual_df = rdf, .statistic = null, .p_value = null, .ss = ss };
        const df1: f64 = @floatFromInt(df);
        const p = fns.betaI(rdf / (rdf + df1 * f), rdf / 2, df1 / 2);
        if (!std.math.isFinite(p)) return error.InvalidComparison;
        return .{ .df = df, .residual_df = rdf, .statistic = f, .p_value = @min(1, @max(0, p)), .ss = ss };
    }
    if (small.sse != null or big.sse != null) return error.InvalidComparison;
    const l0 = small.log_likelihood orelse return error.LikelihoodUnavailable;
    const l1 = big.log_likelihood orelse return error.InvalidComparison;
    if (!std.math.isFinite(l0) or !std.math.isFinite(l1)) return error.InvalidComparison;
    const chi = try delta(2 * (l1 - l0), 2 * @max(@abs(l0), @abs(l1)));
    if (df == 0) return .{ .df = 0, .residual_df = null, .statistic = null, .p_value = null, .ss = null };
    if (chi == 0) return .{ .df = df, .residual_df = null, .statistic = 0, .p_value = 1, .ss = null };
    const p = logistic.chiTail(chi, df);
    if (!std.math.isFinite(p)) return error.InvalidComparison;
    return .{ .df = df, .residual_df = null, .statistic = chi, .p_value = @min(1, @max(0, p)), .ss = null };
}

test "model effects nested model comparison partial F and likelihood ratio" {
    const small: Snapshot = .{ .rank = 1, .n = 3, .rows = 3, .sse = 4 };
    const big: Snapshot = .{ .rank = 2, .n = 3, .rows = 3, .sse = 2 };
    const f = try calculate(small, big, big, null);
    try std.testing.expectEqual(@as(usize, 1), f.df);
    try std.testing.expectApproxEqAbs(@as(f64, 1), f.residual_df.?, 1e-15);
    try std.testing.expectApproxEqAbs(@as(f64, 2), f.ss.?, 1e-15);
    try std.testing.expectApproxEqAbs(@as(f64, 1), f.statistic.?, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), f.p_value.?, 1e-12);
    const lr = try calculate(
        .{ .rank = 1, .n = 10, .rows = 10, .log_likelihood = -5 },
        .{ .rank = 2, .n = 10, .rows = 10, .log_likelihood = -3 },
        .{ .rank = 2, .n = 10, .rows = 10 },
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), lr.df);
    try std.testing.expectApproxEqAbs(@as(f64, 4), lr.statistic.?, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.04550026389635842), lr.p_value.?, 1e-12);
}

/// Only one submodel lives at a time. Preserve the original eligibility
/// mask, reference coding and disk indexes. No N-row copy or re-sort.
pub fn trial(base: *design.Reader, active: []const bool, method: Method, convention: design.likelihood_stats.Convention, beta: []f64) !Snapshot {
    if (active.len != terms.count(base.plan) or base.projection != null) return error.SchemaMismatch;
    const a = base.budget.allocator();
    const map = try a.alloc(?usize, base.width);
    defer a.free(map);
    @memset(map, null);
    var width: usize = @intFromBool(base.plan.intercept);
    if (base.plan.intercept) map[0] = 0;
    for (active, 0..) |included, i| {
        if (!included) continue;
        const term = terms.get(base.plan, base.blocks, i);
        for (map[term.start..][0..term.width]) |*slot| {
            slot.* = width;
            width += 1;
        }
    }
    var view = design.Reader{
        .id = base.id,
        .input = base.input,
        .plan = base.plan,
        .budget = base.budget,
        .width = width,
        .entries = try a.alloc(design.Entry, @min(width, base.entries.len)),
        .projection = .{ .source = base, .map = map },
    };
    defer view.deinit();
    defer base.rewind();
    var fit = switch (method) {
        .least_squares => try design.leastSquares(&view),
        .glm => |options| blk: {
            var opts = options;
            opts.covariance = false;
            opts.diagnostics = null;
            opts.information = .expected;
            break :blk try glm.fit(&view, opts);
        },
    };
    defer fit.deinit();
    if (method == .least_squares or beta.len != 0) {
        if (beta.len != map.len) return error.SchemaMismatch;
        for (beta, map) |*b, col| b.* = if (col) |j| fit.beta[j] else 0;
    }
    return Snapshot.capture(&fit, convention);
}
