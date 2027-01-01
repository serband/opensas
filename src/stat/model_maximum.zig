//! Two-sided simultaneous comparison tails, in units of standard error.
//! Conditional on the common error scale, each law reduces to standard
//! normals. Integrate survival directly to preserve small probabilities.
const std = @import("std");
const f = @import("../functions.zig");
const Sum = @import("reg_fit.zig").Sum;

fn sf(x: f64) f64 {
    return @exp(f.logStdNormTail(x));
}

fn any(p: f64, n: usize) f64 {
    if (p >= 1) return 1;
    return -std.math.expm1(@as(f64, @floatFromInt(n)) * std.math.log1p(-p));
}

pub const Distribution = union(enum) {
    tukey: usize,
    smm: usize,
    dunnett: []const f64,

    // Condition on the maximum for Tukey, or on the shared normal
    // component for Dunnett. SMM uses independent standard normals.
    fn normal(self: Distribution, t: f64, h: f64) f64 {
        if (t >= 40) return 0;
        if (self == .smm) return any(2 * sf(t), self.smm);
        const hi = if (self == .tukey) t / @sqrt(2.0) + 9 else t + 9;
        const steps: i32 = @intFromFloat(@ceil(hi / h));
        var i: i32 = if (self == .tukey) -@as(i32, @intFromFloat(@ceil(9 / h))) else 0;
        var sum: Sum = .{};
        while (i <= steps) : (i += 1) {
            const z = @as(f64, @floatFromInt(i)) * h;
            const value = switch (self) {
                .tukey => |k| blk: {
                    const log_a = f.logStdNormTail(-z);
                    const r = sf(@sqrt(2.0) * t - z) / @exp(log_a);
                    break :blk @as(f64, @floatFromInt(k)) * @exp(@as(f64, @floatFromInt(k - 1)) * log_a) * any(r, k - 1);
                },
                .dunnett => |loads| blk: {
                    var log_p: f64 = 0;
                    for (loads) |loading| {
                        const shift = z * loading;
                        const sd = @sqrt(1 - loading * loading);
                        const tail_p = sf((t - shift) / sd) + sf((t + shift) / sd);
                        if (tail_p >= 1) {
                            log_p = -std.math.inf(f64);
                            break;
                        }
                        log_p += std.math.log1p(-tail_p);
                    }
                    break :blk -std.math.expm1(log_p) * @as(f64, if (i == 0) 1 else 2);
                },
                .smm => unreachable,
            };
            sum.add(@exp(-z * z / 2) * value);
        }
        return std.math.clamp(sum.total() * h / @sqrt(2 * std.math.pi), 0, 1);
    }

    pub fn tail(self: Distribution, t: f64, df: ?f64) !f64 {
        if (!(t >= 0)) return error.InvalidStatistic;
        if (t == 0) return 1;
        if (std.math.isInf(t)) return 0;
        var h: f64 = 0.14;
        if (self == .dunnett) {
            for (self.dunnett) |l| h = @min(h, 0.25 * @sqrt(1 - l * l));
            if (!(h >= 0.001)) return error.NumericalLimit;
        }
        const nu = df orelse return self.normal(t, h);
        if (!(nu >= 1) or !std.math.isFinite(nu)) return error.InvalidDegrees;
        if (nu >= 1e12) return self.normal(t, h);
        // u = log(sqrt(chi-square / nu)). Center the grid near the
        // mode of the product with the normal tail for large t.
        const mode = if (std.math.isFinite(t * t)) -0.5 * std.math.log1p(t * t / nu) else -@log(t) + 0.5 * @log(nu);
        const spread = @sqrt(48 / nu);
        const lo = mode - 42 / nu - spread;
        const step = @min(0.05, 0.2 / @sqrt(nu));
        const steps: usize = @intFromFloat(@ceil((2 * spread + 42 / nu) / step));
        const z = nu / 2;
        const base = if (nu > 100) 0.5 * @log(nu / std.math.pi) - 1 / (6 * nu) + 1 / (45 * nu * nu * nu) else @log(2.0) + z * (@log(z) - 1) - f.lgammaOf(z);
        var sum: Sum = .{};
        for (0..steps + 1) |i| {
            const u = lo + step * @as(f64, @floatFromInt(i));
            const density = @exp(base + z * (2 * u - std.math.expm1(2 * u)));
            if (density > 0) sum.add(density * self.normal(t * @exp(u), h));
        }
        if (!std.math.isFinite(sum.total())) return error.NumericalLimit;
        return std.math.clamp(sum.total() * step, 0, 1);
    }
};

test "model adjustments two-level range agrees with Student t and normal tails" {
    const dist = Distribution{ .tukey = 2 };
    for ([_]f64{ 1, 4, 14, 1000 }) |df| {
        for ([_]f64{ 0.001, 2.1, 9, 22 }) |t| {
            try std.testing.expectApproxEqRel(@import("univ_inference.zig").tProbability(t, df), try dist.tail(t, df), 1e-8);
        }
    }
    try std.testing.expectApproxEqRel(2 * sf(12), try dist.tail(12, null), 1e-10);
}
