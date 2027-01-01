//! Per-observation GLM quantities before applying FREQ and WEIGHT.
//! The binomial response is an event count, with trials=1 for binary data.
const std = @import("std");
const binomial = @import("genmod_binomial.zig");

pub const Family = union(enum) {
    gaussian_identity,
    gaussian_log,
    poisson_identity,
    gamma_inverse,
    binomial_logit,
    poisson_log,
    gamma_log,
    inverse_gaussian_log,
    /// Fixed NB2 alpha or ML starting value in Var(Y) = mu + alpha * mu^2.
    negative_binomial_log: f64,

    pub fn logLink(self: Family) bool {
        return switch (self) {
            .poisson_log, .gamma_log, .inverse_gaussian_log, .negative_binomial_log, .gaussian_log => true,
            else => false,
        };
    }

    pub const Response = struct { mean: f64, derivative: f64 };

    /// Inverse link and slope for response-scale limits and delta errors.
    pub fn response(self: Family, eta: f64) !Response {
        if (!std.math.isFinite(eta)) return error.InvalidMean;
        switch (self) {
            .gaussian_identity => return .{ .mean = eta, .derivative = 1 },
            .poisson_identity => return if (eta > 0) .{ .mean = eta, .derivative = 1 } else error.InvalidMean,
            .gamma_inverse => {
                if (!(eta > 0)) return error.InvalidMean;
                const mu = 1 / eta;
                if (!std.math.isFinite(mu * mu) or mu * mu == 0) return error.InvalidMean;
                return .{ .mean = mu, .derivative = -mu * mu };
            },
            .binomial_logit => {
                const p = binomial.probability(eta);
                return .{ .mean = p, .derivative = p * binomial.probability(-eta) };
            },
            else => {
                const mu = @exp(eta);
                if (!(mu > 0) or !std.math.isFinite(mu)) return error.InvalidMean;
                return .{ .mean = mu, .derivative = mu };
            },
        }
    }

    pub const Weighted = struct { family: Family, weight: f64 };

    /// GENMOD uses a precision weight for NB2, changing the shape to
    /// weight / alpha. Unlike FREQ it does not replicate the count.
    pub fn weighted(self: Family, weight: f64) !Weighted {
        if (self != .negative_binomial_log) return .{ .family = self, .weight = weight };
        const alpha = self.negative_binomial_log / weight;
        if (!(alpha > 0) or !std.math.isFinite(alpha) or !std.math.isFinite(1 / alpha)) return error.InvalidDispersion;
        return .{ .family = .{ .negative_binomial_log = alpha }, .weight = 1 };
    }

    pub fn canonical(self: Family) bool {
        return switch (self) {
            .gaussian_identity, .binomial_logit, .poisson_log, .gamma_inverse => true,
            else => false,
        };
    }

    /// Negative derivative of the score with respect to eta. An inverse
    /// Gaussian row can contribute negative curvature. Test definiteness
    /// only after accumulating the whole matrix.
    pub fn observed(self: Family, y: f64, n: f64, eta: f64) !f64 {
        if (self.canonical()) return (try self.evaluate(y, n, eta)).information;
        const mu = (try self.response(eta)).mean;
        const info = switch (self) {
            .gamma_log => y / mu,
            .poisson_identity => (y / mu) / mu,
            .gaussian_log => mu * (2 * mu - y),
            .inverse_gaussian_log => (2 * (y / mu) - 1) / mu,
            .negative_binomial_log => |a| (mu / (1 + a * mu)) * ((1 + a * y) / (1 + a * mu)),
            else => unreachable,
        };
        if (!std.math.isFinite(info)) return error.InvalidMean;
        return info;
    }

    pub fn validate(self: Family, y: f64, n: f64) !void {
        switch (self) {
            .gaussian_identity, .gaussian_log => {},
            .binomial_logit => {
                if (!binomial.validObservation(y, n) or y != @trunc(y) or n != @trunc(n))
                    return error.InvalidBinomial;
            },
            .poisson_log, .poisson_identity => if (y < 0) return error.NegativeResponse,
            .negative_binomial_log => if (y < 0 or @trunc(y) != y) return error.InvalidCount,
            .gamma_log, .gamma_inverse, .inverse_gaussian_log => if (!(y > 0)) return error.NonPositiveResponse,
        }
    }

    pub fn initial(self: Family, sum: f64, total: f64) !f64 {
        if (!std.math.isFinite(sum) or !std.math.isFinite(total)) return error.Overflow;
        if (self == .gaussian_identity) return sum / total;
        if (self == .binomial_logit) {
            if (sum <= 0 or sum >= total) return error.SingleOutcome;
            return @log(sum) - @log(total - sum);
        }
        if (sum <= 0) return error.InvalidStart;
        if (self == .poisson_identity) return sum / total;
        if (self == .gamma_inverse) return total / sum;
        return @log(sum) - @log(total);
    }

    /// Expected information and score are with respect to eta. Pearson's
    /// contribution is score^2 / information under every supported link.
    pub fn evaluate(self: Family, y: f64, n: f64, eta: f64) !Point {
        if (!std.math.isFinite(eta)) return error.InvalidMean;
        if (self == .binomial_logit) {
            // Compute both tails directly. At eta=50, 1-p rounds to zero.
            const p = binomial.probability(eta);
            const q = binomial.probability(-eta);
            return point(y * q - (n - y) * p, n * p * q, 2 * (bd(y, n * p) + bd(n - y, n * q)));
        }
        if (self == .gaussian_identity) {
            const residual = y - eta;
            return point(residual, 1, residual * residual);
        }
        const mu = (try self.response(eta)).mean;
        const diff = y - mu;
        return switch (self) {
            .poisson_log => point(diff, mu, 2 * bd(y, mu)),
            .poisson_identity => point(diff / mu, 1 / mu, 2 * bd(y, mu)),
            .gaussian_log => point(diff * mu, mu * mu, diff * diff),
            .gamma_inverse => point(-diff, mu * mu, 2 * (bd(mu, y) / mu)),
            .gamma_log => point(diff / mu, 1, 2 * (bd(mu, y) / mu)),
            .inverse_gaussian_log => point(diff / mu / mu, 1 / mu, (diff / mu) * (diff / mu) / y),
            .negative_binomial_log => |alpha| blk: {
                const denom = 1 + alpha * mu;
                const size = 1 / alpha;
                // Split the likelihood ratio into two nonnegative terms.
                const ratio = (1 + alpha * y) / denom;
                const dev = 2 * (bd(y, mu * ratio) + bd(size, size * ratio));
                break :blk point(diff / denom, mu / denom, dev);
            },
            else => unreachable,
        };
    }
};

pub const Point = struct { score: f64, information: f64, deviance: f64 };

fn point(score: f64, info: f64, dev: f64) !Point {
    if (!std.math.isFinite(score) or !(info > 0) or !std.math.isFinite(info) or !std.math.isFinite(dev) or dev < 0)
        return error.InvalidMean;
    return .{ .score = score, .information = info, .deviance = dev };
}

/// x log(x/m) - (x-m). The series avoids subtracting almost equal
/// terms when a cell is fitted to nearly machine precision.
fn bd(x: f64, m: f64) f64 {
    if (x == 0) return m;
    const delta = x - m;
    if (@abs(delta) < m * 0.01) {
        const z = delta / m;
        var term = delta * z;
        var sum = term / 2;
        for (3..12) |k| {
            term *= -z;
            sum += term / @as(f64, @floatFromInt(k * (k - 1)));
        }
        return sum;
    }
    return x * (@log(x) - @log(m)) - delta;
}

test "streamed link tails keep information and near-saturated deviances stay positive" {
    const t = std.testing;
    const binary: Family = .binomial_logit;
    const predicted = try binary.response(50);
    try t.expectEqual(@as(f64, 1), predicted.mean);
    try t.expectApproxEqRel(@as(f64, 1.9287498479639178e-22), predicted.derivative, 1e-14);
    const log: Family = .poisson_log;
    try t.expectError(error.InvalidMean, log.response(1000));
    try t.expectError(error.InvalidMean, log.response(-1000));
    const right = try binary.evaluate(1, 1, 50);
    const left = try binary.evaluate(0, 1, -50);
    try t.expectApproxEqRel(@as(f64, 1.9287498479639178e-22), right.information, 1e-14);
    try t.expectEqual(right.score, -left.score);
    try t.expectApproxEqRel(2 * right.information, left.deviance, 1e-14);
    for ([_]Family{ .poisson_log, .gamma_log, .inverse_gaussian_log, .{ .negative_binomial_log = 0.5 } }, [_]f64{ 9.99999993333333e-17, 9.99999986666667e-17, 9.9999998e-17, 6.66666660740741e-17 }) |family, expected| {
        const value = try family.evaluate(1, 1, @log(@as(f64, 1.00000001)));
        try t.expectApproxEqRel(expected, value.deviance, 2e-7);
    }
}

test "streamed score matches deviance derivative for each supported family" {
    const t = std.testing;
    for ([_]Family{
        .gaussian_identity,    .binomial_logit,                   .poisson_log, .gamma_log,
        .inverse_gaussian_log, .{ .negative_binomial_log = 0.5 },
    }) |family| {
        for ([_]f64{ -0.7, 0.2, 1.25, 1.6 }) |eta| {
            const h = 1e-5;
            const n: f64 = if (family == .binomial_logit) 5 else 1;
            const current = try family.evaluate(2, n, eta);
            const left = try family.evaluate(2, n, eta - h);
            const right = try family.evaluate(2, n, eta + h);
            try t.expectApproxEqAbs(try family.observed(2, n, eta), (left.score - right.score) / (2 * h), 2e-8);
            try t.expectApproxEqAbs(current.score, (left.deviance - right.deviance) / (4 * h), 2e-8);
        }
    }
}
