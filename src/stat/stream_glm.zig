//! Fisher scoring over a replayable sparse design. Each trial point is
//! evaluated in source order. A failed step never publishes a partial fit.
const std = @import("std");
const design = @import("design_reader.zig");
const poisson = @import("poisson_fit.zig");
const Sum = @import("reg_fit.zig").Sum;
const Information = @import("sparse_information.zig").Information;
pub const Family = @import("glm_family.zig").Family;

/// Caller-owned snapshot. Failed fits report the last accepted point
/// without exporting coefficients, matrices, or borrowed row storage.
pub const Diagnostics = struct {
    status: enum { running, converged, iteration_limit, step_failed, separation, singular, failed } = .running,
    iterations: usize = 0,
    deviance: ?f64 = null,
    pearson: ?f64 = null,
    scaled_step: ?f64 = null,
    halvings: usize = 0,
};

pub const Options = struct {
    diagnostics: ?*Diagnostics = null,
    /// Retain the final sparse factor for contrasts and scoring.
    covariance: bool = false,
    family: Family,
    max_iterations: usize = 100,
    tolerance: f64 = 1e-11,
    dispersion: design.likelihood_stats.Dispersion = .unit,
    /// Scoring always uses Fisher steps. Choose the final curvature
    /// independently for coefficient errors, contrasts and predictions.
    information: design.likelihood_stats.Information = .expected,
    /// The historical Poisson adapter requests a dense, ordered alias
    /// screen. Sparse designs normally use explicit reference levels.
    rank_policy: enum { full, hpgenselect } = .full,
};

pub fn logistic(reader: *design.Reader, max_iterations: usize) !design.Fit {
    return fit(reader, .{ .family = .binomial_logit, .max_iterations = max_iterations });
}

/// Standardized information check used by the resident logistic kernel.
/// Track nonzero observations only, then merge in the implicit zeroes.
const Spread = struct {
    n: usize = 0,
    mean: f64 = 0,
    css: f64 = 0,

    fn add(self: *Spread, x: f64) void {
        self.n += 1;
        const delta = x - self.mean;
        self.mean += delta / @as(f64, @floatFromInt(self.n));
        self.css += delta * (x - self.mean);
    }

    fn variance(self: Spread, total: usize) f64 {
        const n: f64 = @floatFromInt(total);
        const fraction = @as(f64, @floatFromInt(self.n)) / n;
        return self.css / n + self.mean * self.mean * fraction * (1 - fraction);
    }
};

fn initialize(reader: *design.Reader, opts: Options, result: *design.Fit, spread: []Spread, likelihood: *design.likelihood_stats.Accumulator) !void {
    const p = reader.width;
    const a = reader.budget.allocator();
    const screen = opts.rank_policy == .hpgenselect;
    const size = if (screen) try std.math.mul(usize, p, p) else 0;
    const cross = try a.alloc(f64, size);
    defer a.free(cross);
    const l = try a.alloc(f64, size);
    defer a.free(l);
    @memset(cross, 0);
    @memset(result.aliased, false);
    var sum: Sum = .{};
    var total: Sum = .{};
    var trials: Sum = .{};
    var frequency: Sum = .{};
    reader.rewind();
    defer reader.rewind();
    while (try reader.nextSparse()) |row| {
        try opts.family.validate(row.y, row.trials);
        result.rows += 1;
        likelihood.add(opts.family, row.y, row.trials, row.frequency, row.weight);
        frequency.add(row.frequency);
        trials.add(row.frequency * row.trials);
        const w = (try opts.family.weighted(row.weight)).weight * row.frequency;
        sum.add(w * row.y);
        total.add(w * row.trials);
        if (spread.len != 0) for (row.entries) |entry| spread[entry.column].add(entry.value);
        if (screen) {
            for (row.entries) |x| for (row.entries) |y| {
                cross[x.column * p + y.column] += w * x.value * y.value;
            };
        }
    }
    if (result.rows == 0) return error.NoObservations;
    result.n = frequency.total();
    if (!std.math.isFinite(result.n) or !std.math.isFinite(trials.total())) return error.Overflow;
    if (opts.family == .binomial_logit) result.trials = trials.total();
    if (screen) {
        for (cross) |v| if (!std.math.isFinite(v)) return error.Overflow;
        poisson.aliases(cross, l, result.aliased);
        if (result.aliased[0]) return error.Singular;
    }
    for (result.aliased) |alias| {
        if (!alias) result.rank += 1;
    }
    if (reader.plan.intercept) result.beta[0] = try opts.family.initial(sum.total(), total.total());
}

const Metrics = struct { deviance: f64, pearson: f64, total_information: f64, separates: bool };

fn evaluate(reader: *design.Reader, family: Family, result: *const design.Fit, beta: []const f64, info: *Information, score: []f64) !Metrics {
    @memset(score, 0);
    info.clear();
    var dev: Sum = .{};
    var pearson: Sum = .{};
    var total: Sum = .{};
    var separates = family == .binomial_logit;
    var seen: usize = 0;
    reader.rewind();
    while (try reader.nextSparse()) |row| {
        seen += 1;
        const eta = row.dot(beta);
        const adjusted = try family.weighted(row.weight);
        const point = try adjusted.family.evaluate(row.y, row.trials, eta);
        const w = row.frequency * adjusted.weight;
        if (!((row.y == row.trials and eta > 0) or (row.y == 0 and eta < 0))) separates = false;
        dev.add(w * point.deviance);
        total.add(w * point.information);
        const z = point.score / @sqrt(point.information);
        pearson.add(w * z * z);
        for (row.entries) |e| {
            if (!result.aliased[e.column]) score[e.column] += w * point.score * e.value;
        }
        try info.update(row.entries, w * point.information, result.aliased);
    }
    if (seen != result.rows) return error.IncompleteRead;
    for (result.aliased, 0..) |alias, i| {
        if (alias) info.diagonal[i] = 1;
    }
    if (!std.math.isFinite(dev.total()) or !std.math.isFinite(pearson.total())) return error.InvalidMean;
    if (!(total.total() > 0) or !std.math.isFinite(total.total())) return error.InvalidMean;
    return .{ .deviance = dev.total(), .pearson = pearson.total(), .total_information = total.total(), .separates = separates };
}

/// Reject an inadmissible candidate and halve the step. Never retry source,
/// budget or scratch-file errors. The accepted pass also provides the next
/// score and information, including at convergence.
fn advance(reader: *design.Reader, opts: Options, result: *design.Fit, current: f64, step: []const f64, trial: []f64, info: *Information, score: []f64) !Metrics {
    var scale: f64 = 1;
    for (0..41) |halvings| {
        for (trial, result.beta, step) |*t, b, d| t.* = b + scale * d;
        const metrics = evaluate(reader, opts.family, result, trial, info, score) catch |err| switch (err) {
            error.InvalidMean => {
                scale *= 0.5;
                continue;
            },
            else => return err,
        };
        if (metrics.deviance <= current + 1e-13 * @max(1, current)) {
            if (opts.diagnostics) |d| d.halvings += halvings;
            @memcpy(result.beta, trial);
            return metrics;
        }
        scale *= 0.5;
    }
    if (opts.diagnostics) |d| d.status = .step_failed;
    return error.NotConverged;
}

/// Replay only the accepted solution. Reuse the sparsity pattern and
/// any fill edges already discovered by the Fisher iterations.
pub fn factorAt(reader: *design.Reader, fit_result: *const design.Fit, kind: design.likelihood_stats.Information, info: *Information, scratch: []f64) !void {
    reader.rewind();
    defer reader.rewind();
    info.clear();
    var seen: usize = 0;
    while (try reader.nextSparse()) |row| {
        const a = try fit_result.family.weighted(row.weight);
        const eta = row.dot(fit_result.beta);
        const h = switch (kind) {
            .expected => (try a.family.evaluate(row.y, row.trials, eta)).information,
            .observed => try a.family.observed(row.y, row.trials, eta),
        };
        try info.update(row.entries, row.frequency * a.weight * h, fit_result.aliased);
        seen += 1;
    }
    if (seen != fit_result.rows) return error.IncompleteRead;
    try info.factor(scratch);
}

pub fn fit(reader: *design.Reader, opts: Options) !design.Fit {
    if (opts.diagnostics) |d| d.* = .{};
    errdefer |err| if (opts.diagnostics) |d| {
        d.status = switch (@as(anyerror, err)) {
            error.NotConverged => if (d.status == .step_failed) .step_failed else .iteration_limit,
            error.Separation => .separation,
            error.Singular => .singular,
            else => .failed,
        };
    };
    if (opts.dispersion == .maximum_likelihood) switch (opts.family) {
        .gaussian_identity, .gamma_log, .inverse_gaussian_log => {},
        else => return error.InvalidDispersion,
    };
    if (opts.family != .binomial_logit and reader.plan.trials != null) return error.SchemaMismatch;
    if (opts.family == .negative_binomial_log) {
        const alpha = opts.family.negative_binomial_log;
        if (!(alpha > 0) or !std.math.isFinite(alpha) or !std.math.isFinite(1 / alpha)) return error.InvalidDispersion;
    }
    if (opts.rank_policy == .hpgenselect and (!reader.plan.intercept or opts.family != .poisson_log))
        return error.InterceptRequired;
    if (!(opts.tolerance > 0) or !std.math.isFinite(opts.tolerance)) return error.InvalidTolerance;
    if (opts.max_iterations == 0) return error.NotConverged;
    const p = reader.width;
    const a = reader.budget.allocator();
    var result = try design.Fit.init(a, p);
    errdefer result.deinit();
    result.family = opts.family;
    result.information = opts.information;
    var info = try Information.init(a, p);
    var transferred = false;
    defer if (!transferred) info.deinit();
    var saved: ?[]f64 = null;
    defer if (saved) |values| a.free(values);
    const score = try a.alloc(f64, p);
    defer a.free(score);
    const step = try a.alloc(f64, p);
    defer a.free(step);
    const trial = try a.alloc(f64, p);
    defer a.free(trial);
    const spread = try a.alloc(Spread, if (opts.family == .binomial_logit) p else 0);
    defer a.free(spread);
    @memset(spread, .{});
    var likelihood = design.likelihood_stats.Accumulator{};
    try initialize(reader, opts, &result, spread, &likelihood);
    defer reader.rewind();
    var metrics = try evaluate(reader, opts.family, &result, result.beta, &info, score);
    const limit = if (opts.rank_policy == .hpgenselect) @min(opts.max_iterations, poisson.max_iterations) else opts.max_iterations;
    while (true) {
        if (opts.diagnostics) |d| {
            d.iterations = result.iterations;
            d.deviance = metrics.deviance;
            d.pearson = metrics.pearson;
            d.scaled_step = null;
        }
        if (metrics.separates) return error.Separation;
        try info.factor(trial);
        @memcpy(step, score);
        try info.solve(step);
        var change: f64 = 0;
        // factor left the original information diagonal in trial. Measure
        // each step in units of its effect on eta, using the weighted RMS
        // of that predictor. A tiny coefficient can multiply huge values.
        const root = @sqrt(metrics.total_information);
        for (step, result.beta, trial) |d, b, diagonal| {
            const inverse_rms = root / @sqrt(diagonal);
            change = @max(change, @abs(d) / @max(inverse_rms, @abs(b)));
        }
        if (opts.diagnostics) |d| d.scaled_step = change;
        const converged = change < opts.tolerance;
        const check = spread.len > 0 and result.iterations >= 8;
        if (converged or check) {
            // Selected inversion overwrites the factor. Only the accepted
            // solution can outlive the fit, never a separation check.
            if (converged and opts.information == .observed and !opts.family.canonical())
                try factorAt(reader, &result, .observed, &info, trial);
            if (converged and opts.covariance) {
                if (result.rank != p) return error.Singular;
                saved = try info.saveValues();
            }
            try info.invertSelected(trial);
            if (check) {
                for (spread, info.diagonal, 0..) |s, variance, j| {
                    if (j == 0 and reader.plan.intercept) continue;
                    if (variance * s.variance(result.rows) > 5000) return error.Separation;
                }
            }
            if (converged) break;
        }
        if (result.iterations >= limit) return error.NotConverged;
        metrics = try advance(reader, opts, &result, metrics.deviance, step, trial, &info, score);
        result.iterations += 1;
    }
    result.deviance = metrics.deviance;
    result.criterion = .{ .pearson = metrics.pearson };
    result.information_entries = info.stored;
    if (opts.dispersion == .pearson) {
        const df = result.n - @as(f64, @floatFromInt(result.rank));
        if (!(df > 0)) return error.NoResidualDegrees;
        result.dispersion = metrics.pearson / df;
    } else if (opts.dispersion == .maximum_likelihood) {
        result.dispersion = try likelihood.mlDispersion(reader, &result);
    }
    result.likelihood = try likelihood.finish(reader, &result, opts.dispersion);
    for (result.se, info.diagonal, result.aliased) |*se, variance, alias| {
        if (alias) continue;
        se.* = @sqrt(result.dispersion * variance);
        if (!std.math.isFinite(se.*)) return error.Overflow;
    }
    if (saved) |values| {
        info.restoreValues(values);
        result.factor = .{ .sparse = info };
        result.design_id = reader.id;
        transferred = true;
    }
    if (opts.diagnostics) |d| d.status = .converged;
    return result;
}

test {
    _ = @import("sparse_information.zig");
    _ = @import("glm_family.zig");
}
