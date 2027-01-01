//! Simultaneous inference by seeded simulation. Store one maximum
//! per draw and replay the same random stream for each contrast.
const std = @import("std");
const Factor = @import("model_inference.zig").Factor;

// Marsaglia and Tsang gamma rejection sampler, including the shape
// augmentation for one residual degree of freedom.
fn scale(rng: std.Random, df: f64) f64 {
    const shape = df / 2;
    const d = (if (shape < 1) shape + 1 else shape) - 1.0 / 3.0;
    const c = 1 / @sqrt(9 * d);
    while (true) {
        const x = rng.floatNorm(f64);
        const root = 1 + c * x;
        if (root <= 0) continue;
        const v = root * root * root;
        const x2 = x * x;
        const u = rng.float(f64);
        if (u >= 1 - 0.0331 * x2 * x2 and @log(u) >= 0.5 * x2 + d * (1 - v + @log(v))) continue;
        const factor = if (shape < 1) std.math.pow(f64, 1 - rng.float(f64), 1 / shape) else 1;
        return @sqrt(d * v * factor / shape);
    }
}

// Project the contrast into covariance coordinates. Reusing the seed
// shares both the Gaussian vector and the chi scale across all pairs,
// even when their coefficients are zero or the family is singular.
pub fn update(samples: []f64, seed: u64, df: ?f64, factor: *const Factor, row: []f64) !void {
    return updateSigned(samples, seed, df, factor, row, 0);
}

/// A zero direction requests the absolute maximum. Signed maxima
/// must start at negative infinity and use the same draw for every row.
pub fn updateSigned(samples: []f64, seed: u64, df: ?f64, factor: *const Factor, row: []f64, direction: f64) !void {
    const norm = @sqrt(try factor.project(row, false));
    if (!(norm > 0)) return error.ZeroVariance;
    for (row) |*x| x.* /= norm;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    for (samples) |*m| {
        var z: f64 = 0;
        for (row) |x| z += x * rng.floatNorm(f64);
        const score = if (direction == 0) @abs(z) else direction * z;
        const value = if (df) |nu| score / scale(rng, nu) else score;
        if (!std.math.isFinite(value)) return error.Overflow;
        m.* = @max(m.*, value);
    }
}

pub fn critical(samples: []f64, alpha: f64) f64 {
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    const index: usize = @intFromFloat(@ceil((1 - alpha) * @as(f64, @floatFromInt(samples.len))));
    return samples[@min(samples.len, index) - 1];
}

pub fn probability(sorted: []const f64, t: f64) f64 {
    var lo: usize = 0;
    var hi = sorted.len;
    while (lo < hi) {
        const i = lo + (hi - lo) / 2;
        if (sorted[i] < t) lo = i + 1 else hi = i;
    }
    return @as(f64, @floatFromInt(sorted.len - lo)) / @as(f64, @floatFromInt(sorted.len));
}
