//! NB2 profile score. Refit the sparse mean model at every trial shape.
//! A precision weight changes the shape. A frequency repeats the row.
const std = @import("std");
const design = @import("design_reader.zig");
const glm = @import("stream_glm.zig");
const reg = @import("reg_fit.zig");
const Sum = reg.Sum;
const gap = @import("model_likelihood.zig").gammaGap;

const powers = [_]u8{ 1, 2, 4, 6, 8, 10 };
const coefficients = [_]f64{ 0.5, 1.0 / 12.0, -1.0 / 120.0, 1.0 / 252.0, -1.0 / 240.0, 1.0 / 132.0 };

// -g'(x) for g(x) = log(x) - digamma(x). The recurrence takes at
// most twelve steps, even for a very large observed count.
fn slope(x: f64) f64 {
    var a = x;
    var result: f64 = 0;
    while (a < 12) : (a += 1) result += 1 / (a * a * (a + 1));
    var power = 1 / (a * a);
    for (powers, coefficients) |p, c| {
        result += @as(f64, @floatFromInt(p)) * c * power;
        power /= if (p == 1) a else a * a;
    }
    return result;
}

const Derivative = struct { score: f64, information: f64, cross: f64 };

/// Derivatives with respect to log(alpha), with beta held fixed. Split
/// off the saturated contribution before taking differences near Poisson.
fn derivative(y: f64, mu: f64, r: f64) !Derivative {
    const z = (y - mu) / (r + mu);
    const diff = if (@abs(z) < 0.01) blk: {
        var term = z * z;
        var sum: f64 = 0;
        for (2..12) |k| {
            sum += term / @as(f64, @floatFromInt(k));
            term *= -z;
        }
        break :blk sum;
    } else z - (@log(r + y) - @log(r + mu));
    var g: f64 = 0;
    var h: f64 = 0;
    if (r < 12) {
        g = r * (gap(r) - gap(r + y));
        h = r * r * (slope(r) - slope(r + y));
    } else {
        const l = std.math.log1p(y / r);
        var power: f64 = 1;
        for (powers, coefficients) |p, c| {
            const k: f64 = @floatFromInt(p);
            g -= c * power * std.math.expm1(-k * l);
            h -= c * k * power * std.math.expm1(-(k + 1) * l);
            power /= if (p == 1) r else r * r;
        }
    }
    const score = r * diff - g;
    const information = score + h - (r * z) * (r * z / (r + y));
    const cross = (r * z) * (mu / (r + mu));
    if (!std.math.isFinite(score) or !std.math.isFinite(information) or !std.math.isFinite(cross)) return error.InvalidDispersion;
    return .{ .score = score, .information = information, .cross = cross };
}

const Profile = struct { score: f64, information: f64 };

fn profile(reader: *design.Reader, result: *const design.Fit, column: ?[]f64) !Profile {
    const alpha = result.family.negative_binomial_log;
    var score = Sum{};
    var info = Sum{};
    if (column) |v| @memset(v, 0);
    reader.rewind();
    defer reader.rewind();
    var seen: usize = 0;
    while (try reader.nextSparse()) |row| {
        const mu = (try result.family.response(row.linearPredictor(result.beta))).mean;
        const d = try derivative(row.y, mu, row.weight / alpha);
        score.add(row.frequency * d.score);
        info.add(row.frequency * d.information);
        if (column) |v| for (row.entries) |e| {
            if (!result.aliased[e.column]) v[e.column] += row.frequency * d.cross * e.value;
        };
        seen += 1;
    }
    if (seen != result.rows) return error.IncompleteRead;
    if (!std.math.isFinite(score.total()) or !std.math.isFinite(info.total())) return error.Overflow;
    return .{ .score = score.total(), .information = info.total() };
}

fn boundary(reader: *design.Reader, opts: glm.Options) !void {
    var initial = opts;
    initial.family = .poisson_log;
    initial.covariance = false;
    initial.information = .expected;
    var poisson = try glm.fitFixed(reader, initial);
    defer poisson.deinit();
    var score = Sum{};
    reader.rewind();
    defer reader.rewind();
    while (try reader.nextSparse()) |row| {
        try opts.family.validate(row.y, 1);
        const mu = (try poisson.family.response(row.linearPredictor(poisson.beta))).mean;
        const diff = row.y - mu;
        score.add(row.frequency * ((diff * diff - row.y) / row.weight));
    }
    if (!std.math.isFinite(score.total())) return error.Overflow;
    // A boundary estimate has no finite two-sided log-Wald interval.
    if (score.total() <= 0) return error.DispersionBoundary;
}

// For joint observed information [A c; c' d], whiten c by A, then
// divide by sqrt(d - c'A^-1 c). This costs one vector, no dense inverse.
fn finish(reader: *design.Reader, result: *design.Fit, retain: bool) !void {
    const info = &result.factor.?.sparse;
    const observed = result.information == .observed;
    const p = result.beta.len;
    if (observed) info.joint = try result.a.alloc(f64, p);
    const final = try profile(reader, result, if (observed) info.joint else null);
    var schur = final.information;
    if (observed) {
        info.solveTranspose(info.joint);
        for (info.joint, info.diagonal) |*u, d| u.* /= @sqrt(d);
        schur -= reg.dot(info.joint, info.joint);
    }
    if (!(schur > 0) or !std.math.isFinite(schur)) return error.Singular;
    const root = @sqrt(schur);
    if (observed) {
        const v = try result.a.alloc(f64, p);
        defer result.a.free(v);
        for (info.joint, info.diagonal, v) |*u, d, *x| {
            u.* /= root;
            x.* = u.* / @sqrt(d);
        }
        try info.solveLower(v);
        for (result.se, result.aliased, v) |*se, alias, change| {
            if (alias) continue;
            se.* = std.math.hypot(se.*, change);
            if (!std.math.isFinite(se.*)) return error.Overflow;
        }
    }
    const se = result.family.negative_binomial_log / root;
    if (!(se > 0) or !std.math.isFinite(se)) return error.Overflow;
    result.alpha_se = se;
    result.likelihood.?.scale_estimated = true;
    if (!retain) {
        result.factor.?.deinit(result.a);
        result.factor = null;
        result.design_id = null;
    }
}

pub fn fit(reader: *design.Reader, options: glm.Options) !design.Fit {
    var opts = options;
    opts.dispersion = .unit;
    opts.diagnostics = null;
    opts.covariance = false;
    opts.information = .expected;
    const start = opts.family.negative_binomial_log;
    if (!(start > 0) or !std.math.isFinite(start) or !std.math.isFinite(1 / start)) return error.InvalidDispersion;
    try boundary(reader, opts);
    var x = @log(start);
    var lo: f64 = -std.math.inf(f64);
    var hi: f64 = std.math.inf(f64);
    // Use conditional curvature for a proposed step. A bracket protects
    // the profile root when the mean model changes at the next alpha.
    for (0..options.max_iterations) |iteration| {
        opts.family = .{ .negative_binomial_log = @exp(x) };
        const d = blk: {
            var trial = try glm.fitFixed(reader, opts);
            defer trial.deinit();
            if (options.diagnostics) |diag| {
                diag.iterations = iteration;
                diag.deviance = trial.deviance;
                diag.pearson = trial.criterion.pearson;
            }
            break :blk try profile(reader, &trial, null);
        };
        const step = if (d.information > 0) d.score / d.information else 0;
        if (d.information > 0 and @abs(step) <= @max(options.tolerance, 1e-10)) {
            opts.information = options.information;
            opts.covariance = true;
            var result = try glm.fitFixed(reader, opts);
            errdefer result.deinit();
            try finish(reader, &result, options.covariance);
            if (options.diagnostics) |diag| diag.status = .converged;
            return result;
        }
        if (d.score > 0) lo = x else hi = x;
        const next = x + step;
        if (d.information > 0 and next > lo and next < hi and @abs(step) <= 2) {
            x = next;
        } else if (std.math.isFinite(lo) and std.math.isFinite(hi)) {
            x = lo + (hi - lo) / 2;
        } else x += if (d.score > 0) @as(f64, 2) else -2;
        if (!std.math.isFinite(@exp(x)) or @exp(x) == 0) return error.InvalidDispersion;
    }
    return error.NotConverged;
}

test "engine GLM log alpha derivatives remain accurate near the Poisson limit" {
    const t = std.testing;
    const d = try derivative(2, 4, 1);
    try t.expectApproxEqAbs(-0.2905620875659, d.score, 1e-12);
    try t.expectApproxEqAbs(0.2394379124341, d.information, 1e-12);
    try t.expectApproxEqAbs(-0.32, d.cross, 1e-14);
    // At alpha zero the score in alpha is ((y-mu)^2 - y)/2.
    const near = try derivative(2, 4, 1e12);
    try t.expectApproxEqRel(1e-12, near.score, 1e-10);
    try t.expectApproxEqRel(-1e-12, near.information, 1e-10);
    const left = try derivative(7, 3, 12 - 1e-9);
    const right = try derivative(7, 3, 12 + 1e-9);
    try t.expectApproxEqAbs(left.score, right.score, 1e-9);
    try t.expectApproxEqAbs(left.information, right.information, 1e-9);
}
