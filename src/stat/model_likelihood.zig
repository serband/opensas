//! Likelihood at the accepted fit. Accumulate saturated contributions
//! during discovery. Subtracting half the deviance avoids reevaluating
//! the predictors and stays accurate for nearly saturated cells.
const std = @import("std");
const design = @import("design_reader.zig");
const Family = @import("glm_family.zig").Family;
const Sum = @import("reg_fit.zig").Sum;
const log_tau = @log(2.0 * std.math.pi);

pub const Dispersion = enum { unit, pearson, maximum_likelihood };
pub const Information = enum { expected, observed };
pub const Convention = enum { genmod, logistic, logistic_full };

pub const Criteria = struct {
    parameters: usize,
    observations: f64,
    minus2logl: f64,
    aic: f64,
    aicc: ?f64,
    bic: f64,
};

pub const Likelihood = struct {
    /// GENMOD's scale-adjusted Log Likelihood and Full Log Likelihood.
    log_likelihood: ?f64,
    full: f64,
    unscaled: f64,
    scale_estimated: bool,

    pub fn criteria(self: Likelihood, fit: *const design.Fit, convention: Convention) !Criteria {
        const n = if (convention == .genmod) fit.n else fit.trials orelse return error.InvalidFamily;
        if (fit.firth_penalty != null and convention == .genmod) return error.InvalidFamily;
        const ordinary = if (convention == .logistic) self.unscaled else self.full;
        const ll = ordinary + (fit.firth_penalty orelse 0);
        const k = fit.rank + @as(usize, @intFromBool(self.scale_estimated));
        const p: f64 = @floatFromInt(k);
        const aic = -2 * ll + 2 * p;
        const correction_n = fit.n;
        const aicc: ?f64 = if (correction_n > p + 1)
            aic + 2 * p * (p + 1) / (correction_n - p - 1)
        else if (convention != .genmod) -2 * ll + 2 * p * (p + 2) else null;
        const bic = -2 * ll + p * @log(n);
        if (!std.math.isFinite(bic) or !std.math.isFinite(aic)) return error.Overflow;
        return .{ .parameters = k, .observations = n, .minus2logl = -2 * ll, .aic = aic, .aicc = aicc, .bic = bic };
    }
};

fn stirlingError(x: f64) f64 {
    const z = 1 / (x * x);
    return (1.0 / 12.0 - z * (1.0 / 360.0 - z * (1.0 / 1260.0 - z * (1.0 / 1680.0 - z / 1188)))) / x;
}

// log density of a unit-mean Gamma at its mean.
fn gammaPeak(x: f64) f64 {
    if (x >= 12) return 0.5 * (@log(x) - log_tau) - stirlingError(x);
    return x * @log(x) - x - std.math.lgamma(f64, x);
}

fn poissonPeak(y: f64) f64 {
    if (y == 0) return 0;
    if (y >= 12) return -0.5 * (log_tau + @log(y)) - stirlingError(y);
    return y * @log(y) - y - std.math.lgamma(f64, y + 1);
}

fn xlogRatio(x: f64, n: f64) f64 {
    if (x == 0) return 0;
    return x * (if (x > n / 2) std.math.log1p((x - n) / n) else @log(x / n));
}

/// log(x)-digamma(x). Recurrence for small shapes, expansion for large
/// ones. Taking the difference analytically avoids cancellation.
pub fn gammaGap(x: f64) f64 {
    var a = x;
    var gap: f64 = 0;
    while (a < 12) : (a += 1) gap += 1 / a - std.math.log1p(1 / a);
    const z = 1 / (a * a);
    return gap + 0.5 / a + z * (1.0 / 12.0 - z * (1.0 / 120.0 - z * (1.0 / 252.0 - z * (1.0 / 240.0 - z / 132))));
}

pub const Accumulator = struct {
    kernel: Sum = .{},
    full: Sum = .{},
    unequal_weight: bool = false,

    pub fn add(self: *Accumulator, family: Family, y: f64, n: f64, freq: f64, weight: f64) void {
        const mass = freq * weight;
        switch (family) {
            .gaussian_identity, .gaussian_log => self.full.add(0.5 * freq * @log(weight)),
            .inverse_gaussian_log => self.full.add(0.5 * freq * (@log(weight) - 3 * @log(y))),
            .gamma_log, .gamma_inverse => {
                self.full.add(-freq * @log(y));
                self.unequal_weight = self.unequal_weight or weight != 1;
            },
            .binomial_logit => {
                self.kernel.add(mass * (xlogRatio(y, n) + xlogRatio(n - y, n)));
                self.full.add(mass * (poissonPeak(y) + poissonPeak(n - y) - poissonPeak(n)));
            },
            .poisson_log, .poisson_identity => {
                if (y != 0) self.kernel.add(mass * (y * @log(y) - y));
                self.full.add(mass * poissonPeak(y));
            },
            .negative_binomial_log => |alpha| {
                const size = weight / alpha;
                const peak = poissonPeak(y) + gammaPeak(size) - gammaPeak(size + y);
                self.full.add(freq * peak);
                self.kernel.add(freq * (peak + std.math.lgamma(f64, y + 1)));
            },
        }
    }

    // Weighted Gamma uses shape WEIGHT / phi. Each pass needs only a
    // scalar sum. The unweighted case never rereads the design.
    fn gammaSum(self: Accumulator, reader: *design.Reader, n: f64, phi: f64, comptime gap: bool) !f64 {
        if (!self.unequal_weight) return n * (if (gap) gammaGap(1 / phi) else gammaPeak(1 / phi));
        var sum: Sum = .{};
        reader.rewind();
        defer reader.rewind();
        while (try reader.nextSparse()) |row| {
            const a = row.weight / phi;
            sum.add(if (gap) row.mass() * gammaGap(a) else row.frequency * gammaPeak(a));
        }
        return sum.total();
    }

    pub fn mlDispersion(self: Accumulator, reader: *design.Reader, fit: *const design.Fit) !f64 {
        const dev = fit.deviance.?;
        if (!(dev > 0)) return error.InvalidDispersion;
        const upper = dev / fit.n;
        if (fit.family != .gamma_log and fit.family != .gamma_inverse) return upper;
        // For positive a, 1/(2a) < log(a)-psi(a) < 1/a.
        // A bracketed secant step converges without a trigamma pass.
        var lo = upper / 2;
        var hi = upper;
        var left = try self.gammaSum(reader, fit.n, lo, true) - dev / 2;
        var right = try self.gammaSum(reader, fit.n, hi, true) - dev / 2;
        if (@abs(right) <= 1e-13 * dev) return hi;
        for (0..48) |iteration| {
            const x = if (iteration < 8) lo - left * (hi - lo) / (right - left) else (lo + hi) / 2;
            if (!(x >= lo and x <= hi)) return error.InvalidDispersion;
            const delta = try self.gammaSum(reader, fit.n, x, true) - dev / 2;
            if (@abs(delta) <= 1e-12 * dev or hi - lo < 1e-12 * hi) return x;
            if (delta > 0) {
                hi = x;
                right = delta;
            } else {
                lo = x;
                left = delta;
            }
        }
        return error.NotConverged;
    }

    pub fn finish(self: Accumulator, reader: *design.Reader, fit: *const design.Fit, method: Dispersion) !?Likelihood {
        const ml = method == .maximum_likelihood;
        const dev = if (fit.criterion == .sse) fit.criterion.sse else fit.deviance.?;
        const phi = if (fit.criterion == .sse) dev / fit.n else fit.dispersion;
        var full = self.full.total();
        var kernel: ?f64 = null;
        switch (fit.family) {
            .poisson_log, .poisson_identity, .binomial_logit, .negative_binomial_log => {
                full -= dev / 2;
                if (phi > 0) kernel = (self.kernel.total() - dev / 2) / phi;
            },
            else => {
                // A perfect fit has no finite continuous ML log likelihood.
                if (!(phi > 0)) return null;
                full -= dev / (2 * phi);
                if (fit.family == .gamma_log or fit.family == .gamma_inverse) {
                    full += try self.gammaSum(reader, fit.n, phi, false);
                } else full -= 0.5 * fit.n * (log_tau + @log(phi));
                kernel = full;
            },
        }
        if (!std.math.isFinite(full) or (kernel != null and !std.math.isFinite(kernel.?))) return error.Overflow;
        const unscaled = if (fit.family == .binomial_logit or fit.family == .poisson_log or fit.family == .poisson_identity or fit.family == .negative_binomial_log)
            self.kernel.total() - dev / 2
        else
            full;
        if (!std.math.isFinite(unscaled)) return error.Overflow;
        return .{ .full = full, .unscaled = unscaled, .log_likelihood = kernel, .scale_estimated = ml };
    }
};
