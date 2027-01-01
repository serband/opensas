//! Conditional normal probability for analysis of means. For independent
//! means with normalized precisions w, standardize independent normals X
//! after conditioning on sum(sqrt(w_i) X_i) = 0. The resulting variances
//! are 1-w_i. Fourier inversion evaluates the density at zero after each
//! X_i has been restricted to its own symmetric interval.
const std = @import("std");
const f = @import("../functions.zig");
const Sum = @import("reg_fit.zig").Sum;
const pi: f64 = std.math.pi;
const root = @sqrt(2 * pi);

const Pair = struct { re: f64, im: f64 };

// The omitted tails of the transform are 2*phi(a) times the real part
// of exp(i*a*b) times the Mills ratio at a-i*b. For bounded frequencies
// write that ratio as E[exp(g^2/2-i*g*Z)/(a+g-i*(b+Z))] with Z normal.
// The shift g moves the pole away from the real quadrature nodes.
const shift = 2.75;
const step = 0.45;
const grid = blk: {
    var nodes: [41]Pair = undefined;
    for (&nodes, 0..) |*node, i| {
        const z = step * (@as(f64, @floatFromInt(i)) - 20);
        const weight = step / root * @exp((shift * shift - z * z) / 2);
        node.* = .{ .re = weight * @cos(shift * z), .im = -weight * @sin(shift * z) };
    }
    break :blk nodes;
};

fn mills(a: f64, b: f64) Pair {
    var re: f64 = 0;
    var im: f64 = 0;
    if (a * a + b * b < 64) {
        const x = a + shift;
        for (grid, 0..) |v, i| {
            const y = b + step * (@as(f64, @floatFromInt(i)) - 20);
            const d = 1 / (x * x + y * y);
            re += (v.re * x - v.im * y) * d;
            im += (v.im * x + v.re * y) * d;
        }
    } else {
        // Laplace's continued fraction 1/(z + 1/(z + 2/(z + ...))).
        var j: usize = if (b > 30) 6 else 16;
        while (j > 0) : (j -= 1) {
            const x = a + @as(f64, @floatFromInt(j)) * re;
            const y = b - @as(f64, @floatFromInt(j)) * im;
            const d = 1 / (x * x + y * y);
            re = x * d;
            im = y * d;
        }
    }
    return .{ .re = re, .im = im };
}

fn omitted(a: f64, b: f64, density: f64) f64 {
    if (b == 0) return 2 * @exp(f.logStdNormTail(a));
    const m = mills(a, b);
    return density * (@cos(a * b) * m.re - @sin(a * b) * m.im);
}

pub fn normal(w: []const f64, t: f64) !f64 {
    const n: f64 = @floatFromInt(w.len);
    const raw = 2 * @exp(f.logStdNormTail(t));
    if (raw == 0 or t == 0) return raw;
    const upper = @min(1, raw * n);
    var support: f64 = 0;
    for (w) |v| support += @sqrt(v * (1 - v));
    // A period equal to the half-width leaves no overlapping mass
    // at zero. At period 12 the images are bounded by normal densities.
    // For small intervals sum the CDF, otherwise integrate the difference
    // of the untruncated and truncated products to retain small tails.
    const direct = t >= 3;
    const period = if (direct) 12 else @min(12, support * t);
    if (!(period > 1e-12)) return 1;
    const h = 2 * pi / period;
    const factor = root / period;
    var sum: Sum = .{};
    for (0..16384) |j| {
        const k: f64 = @floatFromInt(j);
        var product: f64 = 1;
        var difference: f64 = 0;
        var bound: f64 = 1;
        var power: usize = 0;
        for (w) |v| {
            const a = t * @sqrt(1 - v);
            const b = k * h * @sqrt(v);
            const density = 2 / root * @exp(-0.5 * a * a);
            const all = @exp(-0.5 * b * b);
            const outside = omitted(a, b, density);
            difference = difference * all + product * outside;
            product *= all - outside;

            // Integration by parts gives |CF| <= 2*phi(0)/b. For
            // b >= 1, b*exp(-b^2/2) decreases and the omitted tails
            // have magnitude <= 4*phi(a)/b. Use the tighter envelope.
            if (b >= 1) {
                bound *= @min(2 / root, b * all + 2 * density) / b;
                power += 1;
            }
        }
        sum.add((if (direct) difference else product) * @as(f64, if (j == 0) 1 else 2));
        if (power < 2 or k * h < 10) continue;
        const remainder = 2 * factor * k * bound / @as(f64, @floatFromInt(power - 1));
        if (remainder > 2e-9 * (if (direct) upper else @as(f64, 1))) continue;
        const p = if (direct) factor * sum.total() else 1 - factor * sum.total();
        if (!std.math.isFinite(p)) return error.NumericalLimit;
        return std.math.clamp(p, raw, upper);
    }
    return error.NumericalLimit;
}

test "model adjustments truncated normal Fourier transform at low and high frequencies" {
    // R integrate(function(x) dnorm(x)*cos(b*x), -a, a).
    const cases = [_][3]f64{
        .{ 0.5, 1.1, 0.3645312156278776 },
        .{ 0.07, 17, 0.043544635946137 },
        .{ 1, 6.999, 0.037550823040224474 },
        .{ 2.4, 3.2, 0.013167804996776078 },
        .{ 5, 7, 6.5841299089042075e-8 },
        .{ 0.05, 100, -0.0076434438729266049 },
    };
    for (cases) |row| {
        const a, const b, const expected = row;
        const got = @exp(-0.5 * b * b) - omitted(a, b, 2 / root * @exp(-0.5 * a * a));
        try std.testing.expectApproxEqAbs(expected, got, 2e-13);
    }
}
