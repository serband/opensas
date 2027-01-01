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
    separation: enum { none, complete, quasi } = .none,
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
    /// Jeffreys penalty for full-rank logistic fits, explicitly opt in.
    firth: bool = false,
    family: Family,
    max_iterations: usize = 100,
    tolerance: f64 = 1e-11,
    /// For NB2, maximum likelihood estimates alpha, using the supplied
    /// positive family parameter as the starting value.
    dispersion: design.likelihood_stats.Dispersion = .unit,
    /// Scoring always uses Fisher steps. Choose the final curvature
    /// independently for coefficient errors, contrasts and predictions.
    information: design.likelihood_stats.Information = .expected,
    /// The historical Poisson adapter requests a dense, ordered alias
    /// screen. Sparse designs normally use explicit reference levels.
    /// Ordered QR is opt-in because the temporary screen is quadratic
    /// in design width. Full-rank sparse fits keep their original cost.
    rank_policy: enum { full, ordered, hpgenselect } = .full,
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
    // Center log offsets with log-sum-exp, including very large shifts
    // that would overflow if exponentiated individually.
    var maximum: f64 = -std.math.inf(f64);
    var shifted: Sum = .{};
    var minimum: f64 = std.math.inf(f64);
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
        const mass = w * row.trials;
        total.add(mass);
        if (reader.hasOffset()) {
            minimum = @min(minimum, row.offset);
            if (opts.family.logLink()) {
                if (row.offset > maximum) {
                    const previous = shifted.total() * @exp(maximum - row.offset);
                    shifted = .{};
                    shifted.add(previous);
                    maximum = row.offset;
                }
                shifted.add(mass * @exp(row.offset - maximum));
            } else shifted.add(mass * row.offset);
        }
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
    if (reader.plan.intercept) {
        var start = if (opts.firth)
            try opts.family.initial(sum.total() + 0.5, total.total() + 1)
        else
            try opts.family.initial(sum.total(), total.total());
        if (reader.hasOffset()) {
            const center = if (opts.family.logLink()) maximum + @log(shifted.total()) - @log(total.total()) else shifted.total() / total.total();
            // Both links require eta > 0 on every training row.
            const positive = opts.family == .gamma_inverse or opts.family == .poisson_identity;
            start -= if (positive and start - center + minimum <= 0) minimum else center;
            if (!std.math.isFinite(start)) return error.InvalidStart;
        }
        result.beta[0] = start;
    }
}

const Metrics = struct {
    deviance: f64,
    pearson: f64,
    total_information: f64,
    separates: bool,
    penalty: f64 = 0,

    fn objective(self: Metrics) f64 {
        return self.deviance - 2 * self.penalty;
    }

    fn penalize(self: *Metrics, info: *Information, diagonal: []f64) !void {
        try info.factor(diagonal);
        var logdet: Sum = .{};
        for (info.diagonal) |d| logdet.add(@log(d));
        self.penalty = logdet.total() / 2;
        if (!std.math.isFinite(self.penalty)) return error.Overflow;
    }
};

/// Firth score adjustment, h_i (1/2 - p_i) x_i. Use the inverse on
/// the filled pattern for a single extra replay, then restore the factor
/// for the step and for the ordinary information covariance at the mode.
fn firthStep(reader: *design.Reader, result: *const design.Fit, info: *Information, augmented: *Information, step: []f64, scratch: []f64) !f64 {
    const saved = try info.saveValues();
    defer info.a.free(saved);
    defer info.restoreValues(saved);
    try info.invertSelected(scratch);
    var seen: usize = 0;
    var total: Sum = .{};
    augmented.clear();
    reader.rewind();
    while (try reader.nextSparse()) |row| {
        const response = try result.family.response(row.linearPredictor(result.beta));
        const leverage = response.derivative * try info.trainingVariance(row.entries);
        const h = row.mass() * row.trials * leverage;
        const correction = h * (0.5 - response.mean);
        if (!std.math.isFinite(correction)) return error.Overflow;
        for (row.entries) |e| step[e.column] += e.value * correction;
        // Holding h fixed is equivalent to adding h/2 successes and
        // h/2 failures. This step also works for low-weight singletons
        // where the ordinary Fisher direction can oscillate or diverge.
        const w = (row.mass() * row.trials + h) * response.derivative;
        total.add(w);
        try augmented.update(row.entries, w, result.aliased);
        seen += 1;
    }
    if (seen != result.rows) return error.IncompleteRead;
    try augmented.factor(scratch);
    try augmented.solve(step);
    if (!std.math.isFinite(total.total())) return error.Overflow;
    return total.total();
}

// A large variance alone can mean collinearity. Look for a diverging
// Fisher direction: all mixed cells stay put, the remaining pure cells
// move towards their observed outcome and at least one moves strictly.
fn separatingStep(reader: *design.Reader, step: []const f64) !bool {
    reader.rewind();
    var strict = false;
    while (try reader.nextSparse()) |row| {
        const d = row.dot(step);
        if ((row.y > 0 and d < -1e-9) or (row.y < row.trials and d > 1e-9)) return false;
        if (@abs(d) > 0.1) strict = true;
    }
    return strict;
}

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
        const direction = row.dot(beta);
        const eta = row.offset + direction;
        const adjusted = try family.weighted(row.weight);
        const point = try adjusted.family.evaluate(row.y, row.trials, eta);
        const w = row.frequency * adjusted.weight;
        if (!((row.y == row.trials and direction > 0) or (row.y == 0 and direction < 0))) separates = false;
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
fn advance(reader: *design.Reader, opts: Options, result: *design.Fit, current: f64, step: []const f64, trial: []f64, info: *Information, score: []f64, diagonal: []f64) !Metrics {
    var scale: f64 = 1;
    for (0..41) |halvings| {
        for (trial, result.beta, step) |*t, b, d| t.* = b + scale * d;
        var metrics = evaluate(reader, opts.family, result, trial, info, score) catch |err| switch (err) {
            error.InvalidMean => {
                scale *= 0.5;
                continue;
            },
            else => return err,
        };
        if (opts.firth) metrics.penalize(info, diagonal) catch |err| switch (err) {
            error.Singular => {
                scale *= 0.5;
                continue;
            },
            else => return err,
        };
        if (metrics.objective() <= current + 1e-13 * @max(1, @abs(current))) {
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
        const eta = row.linearPredictor(fit_result.beta);
        const h = switch (kind) {
            .expected => (try a.family.evaluate(row.y, row.trials, eta)).information,
            .observed => try a.family.observed(row.y, row.trials, eta),
        };
        try info.update(row.entries, row.frequency * a.weight * h, fit_result.aliased);
        seen += 1;
    }
    if (seen != fit_result.rows) return error.IncompleteRead;
    for (fit_result.aliased, 0..) |alias, i| {
        if (alias) info.diagonal[i] = 1;
    }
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
    if (opts.firth and (opts.family != .binomial_logit or opts.dispersion != .unit or opts.rank_policy != .full))
        return error.InvalidPenalty;
    if (opts.family == .negative_binomial_log and opts.dispersion == .maximum_likelihood)
        return @import("negative_binomial_ml.zig").fit(reader, opts);
    return fitFixed(reader, opts);
}

pub fn fitFixed(reader: *design.Reader, opts: Options) !design.Fit {
    if (opts.dispersion == .maximum_likelihood) switch (opts.family) {
        .gaussian_identity, .gaussian_log, .gamma_log, .gamma_inverse, .inverse_gaussian_log => {},
        else => return error.InvalidDispersion,
    };
    if (reader.plan.offset) |o| if (o == .exposure and !opts.family.logLink()) return error.InvalidExposure;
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
    var augmented = if (opts.firth) try Information.init(a, p) else undefined;
    defer if (opts.firth) augmented.deinit();
    const diagonal = try a.alloc(f64, if (opts.firth) p else 0);
    defer a.free(diagonal);
    const spread = try a.alloc(Spread, if (opts.family == .binomial_logit and !opts.firth) p else 0);
    defer a.free(spread);
    @memset(spread, .{});
    var likelihood = design.likelihood_stats.Accumulator{};
    try initialize(reader, opts, &result, spread, &likelihood);
    if (opts.rank_policy == .ordered) try design.orderedRank(reader, &result, if (opts.covariance) &info else null);
    defer reader.rewind();
    var metrics = try evaluate(reader, opts.family, &result, result.beta, &info, score);
    if (opts.firth) try metrics.penalize(&info, diagonal);
    const limit = if (opts.rank_policy == .hpgenselect) @min(opts.max_iterations, poisson.max_iterations) else opts.max_iterations;
    while (true) {
        if (opts.diagnostics) |d| {
            d.iterations = result.iterations;
            d.deviance = metrics.deviance;
            d.pearson = metrics.pearson;
            d.scaled_step = null;
        }
        if (metrics.separates and !opts.firth) {
            if (opts.diagnostics) |d| d.separation = .complete;
            return error.Separation;
        }
        @memcpy(step, score);
        const total = if (opts.firth) try firthStep(reader, &result, &info, &augmented, step, trial) else blk: {
            try info.factor(trial);
            try info.solve(step);
            break :blk metrics.total_information;
        };
        var change: f64 = 0;
        // factor left the original information diagonal in scratch. Measure
        // each step in units of its effect on eta, using the weighted RMS
        // of that predictor. A tiny coefficient can multiply huge values.
        const root = @sqrt(total);
        for (step, result.beta, trial) |d, b, original| {
            const inverse_rms = root / @sqrt(original);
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
                if (result.rank + info.dependencies.len != p) return error.Singular;
                saved = try info.saveValues();
            }
            try info.invertSelected(trial);
            if (check) {
                for (spread, info.diagonal, 0..) |s, variance, j| {
                    if (result.aliased[j] or (j == 0 and reader.plan.intercept)) continue;
                    if (variance * s.variance(result.rows) > 5000) {
                        if (!try separatingStep(reader, step)) break;
                        if (opts.diagnostics) |d| d.separation = .quasi;
                        return error.Separation;
                    }
                }
            }
            if (converged) break;
        }
        if (result.iterations >= limit) return error.NotConverged;
        metrics = try advance(reader, opts, &result, metrics.objective(), step, trial, &info, score, diagonal);
        result.iterations += 1;
    }
    if (opts.firth) result.firth_penalty = metrics.penalty;
    result.deviance = metrics.deviance;
    result.criterion = .{ .pearson = metrics.pearson };
    result.information_entries = info.stored;
    if (opts.dispersion == .pearson) {
        const df = result.n - @as(f64, @floatFromInt(result.rank));
        if (!(df > 0)) return error.NoResidualDegrees;
        result.dispersion = metrics.pearson / df;
        result.pearson_scale = true;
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
