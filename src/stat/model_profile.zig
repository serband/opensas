//! One-dimensional profile likelihood on the original complete cases.
//! Each trial owns its fit, borrows the training encoder and replays WORK.
const std = @import("std");
const design = @import("design_reader.zig");
const glm = @import("stream_glm.zig");

pub const Parameter = union(enum) { coefficient: usize, nb_alpha };
pub const Options = struct {
    alpha: f64 = 0.05,
    max_iterations: usize = 64,
    max_expansions: usize = 16,
    fit_iterations: usize = 100,
    tolerance: f64 = 1e-8,
};
pub const Point = struct {
    full: f64,
    twice_drop: f64,
    dispersion: f64,
    nb_alpha: ?f64,
    rank: usize,
};
pub const Interval = struct { estimate: f64, lower: f64, upper: f64 };

fn validate(rows: *design.Reader, fit: *const design.Fit, parameter: Parameter) !void {
    if (rows.projection != null or rows.id != fit.design_id or rows.width != fit.beta.len) return error.SchemaMismatch;
    if (fit.firth_penalty != null or fit.pearson_scale or fit.criterion != .pearson or fit.likelihood == null)
        return error.LikelihoodUnavailable;
    if (fit.rank != rows.width) return error.NonEstimable;
    switch (parameter) {
        .coefficient => |i| if (i >= rows.width) return error.SchemaMismatch,
        .nb_alpha => if (fit.alpha_se == null) return error.InvalidDispersion,
    }
}

/// If supplied, beta receives the solution in the original column order,
/// including the constrained value. No output is written on a failed fit.
pub fn constrain(rows: *design.Reader, fit: *const design.Fit, parameter: Parameter, value: f64, opts: Options, beta: ?[]f64) !Point {
    try validate(rows, fit, parameter);
    if (!std.math.isFinite(value)) return error.InvalidConstraint;
    if (beta) |b| if (b.len != rows.width or b.ptr == fit.beta.ptr or b.ptr == fit.se.ptr) return error.SchemaMismatch;
    const a = rows.budget.allocator();
    const map = try a.alloc(?usize, rows.width);
    defer a.free(map);
    var plan = rows.plan;
    var options = glm.Options{
        .family = fit.family,
        .dispersion = if (fit.likelihood.?.scale_estimated) .maximum_likelihood else .unit,
        .max_iterations = opts.fit_iterations,
    };
    const fixed: ?usize = switch (parameter) {
        .coefficient => |i| blk: {
            if (i == 0) plan.intercept = false;
            break :blk i;
        },
        .nb_alpha => blk: {
            if (value <= 0) return error.InvalidDispersion;
            options.family = .{ .negative_binomial_log = value };
            options.dispersion = .unit;
            break :blk null;
        },
    };
    var width: usize = 0;
    for (map, 0..) |*slot, i| {
        slot.* = if (i == fixed) null else width;
        if (i != fixed) width += 1;
    }
    var view = design.Reader{
        .id = rows.id,
        .input = rows.input,
        .budget = rows.budget,
        .plan = plan,
        .width = width,
        .entries = try a.alloc(design.Entry, @min(width, rows.entries.len)),
        .projection = .{ .source = rows, .map = map, .fixed = if (fixed) |i| .{ .column = i, .value = value } else null },
    };
    defer view.deinit();
    defer rows.rewind();
    var trial = try glm.fit(&view, options);
    defer trial.deinit();
    if (trial.rows != fit.rows or trial.n != fit.n) return error.IncompleteRead;
    const ll = trial.likelihood orelse return error.LikelihoodUnavailable;
    const drop = 2 * (fit.likelihood.?.full - ll.full);
    if (!std.math.isFinite(drop) or drop < -1e-10 * @max(1, @abs(ll.full))) return error.InvalidComparison;
    if (beta) |b| for (b, map) |*v, j| {
        v.* = if (j) |k| trial.beta[k] else value;
    };
    return .{
        .full = ll.full,
        .twice_drop = @max(0, drop),
        .dispersion = trial.dispersion,
        .nb_alpha = if (trial.family == .negative_binomial_log) trial.family.negative_binomial_log else null,
        .rank = trial.rank,
    };
}

const Search = struct {
    rows: *design.Reader,
    fit: *const design.Fit,
    parameter: Parameter,
    opts: Options,
    target: f64,
    center: f64,

    fn endpoint(self: Search, step: f64) !f64 {
        var inside = self.center;
        var delta = step;
        var outside = self.center;
        for (0..self.opts.max_expansions) |_| {
            outside = self.center + delta;
            if (outside == inside or !std.math.isFinite(outside)) return error.ProfileBoundary;
            const value = try self.natural(outside);
            const point = try constrain(self.rows, self.fit, self.parameter, value, self.opts, null);
            if (point.twice_drop >= self.target) break;
            inside = outside;
            delta *= 2;
        } else return error.ProfileNotBracketed;
        for (0..self.opts.max_iterations) |_| {
            const x = inside + (outside - inside) / 2;
            const value = try self.natural(x);
            const point = try constrain(self.rows, self.fit, self.parameter, value, self.opts, null);
            if (@abs(point.twice_drop - self.target) <= self.opts.tolerance * self.target) return value;
            if (x == inside or x == outside) break;
            if (point.twice_drop < self.target) inside = x else outside = x;
        }
        return error.NotConverged;
    }

    fn natural(self: Search, x: f64) !f64 {
        if (self.parameter == .coefficient) return x;
        const alpha = @exp(x);
        if (!(alpha > 0) or !std.math.isFinite(alpha)) return error.ProfileBoundary;
        return alpha;
    }
};

pub fn interval(rows: *design.Reader, fit: *const design.Fit, parameter: Parameter, opts: Options) !Interval {
    try validate(rows, fit, parameter);
    if (!(opts.tolerance > 0 and opts.tolerance < 1)) return error.InvalidTolerance;
    const z = (try fit.coefficientTests(opts.alpha)).critical;
    const estimate = switch (parameter) {
        .coefficient => |i| fit.beta[i],
        .nb_alpha => fit.family.negative_binomial_log,
    };
    const step = switch (parameter) {
        .coefficient => |i| fit.se[i],
        .nb_alpha => fit.alpha_se.? / estimate,
    };
    if (!(step > 0) or !std.math.isFinite(step)) return error.NonEstimable;
    const search = Search{
        .rows = rows,
        .fit = fit,
        .parameter = parameter,
        .opts = opts,
        .target = z * z,
        .center = if (parameter == .nb_alpha) @log(estimate) else estimate,
    };
    return .{ .estimate = estimate, .lower = try search.endpoint(-step), .upper = try search.endpoint(step) };
}
