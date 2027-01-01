//! Common Poisson log-link kernels for a resident or replayed design.
const std = @import("std");

pub const max_iterations = 100;
pub const tolerance = 1e-11;

/// Sequential Cholesky sweep in design order, retaining the first
/// independent columns. g and l are square with out.len columns.
pub fn aliases(g: []const f64, l: []f64, out: []bool) void {
    const p = out.len;
    @memset(l, 0);
    for (0..p) |j| {
        var d = g[j * p + j];
        for (0..j) |k| if (!out[k]) {
            d -= l[j * p + k] * l[j * p + k];
        };
        out[j] = !(g[j * p + j] > 0) or !(d > 1e-9 * g[j * p + j]);
        if (out[j]) continue;
        const root = @sqrt(d);
        l[j * p + j] = root;
        for (j + 1..p) |i| {
            var v = g[i * p + j];
            for (0..j) |k| if (!out[k]) {
                v -= l[i * p + k] * l[j * p + k];
            };
            l[i * p + j] = v / root;
        }
    }
}

pub fn accumulate(xr: []const f64, v: f64, w: f64, keep: []const usize, beta: []const f64, g: []f64, h: []f64) f64 {
    const q = keep.len;
    var eta: f64 = 0;
    for (keep, 0..) |j, k| eta += xr[j] * beta[k];
    const m = @exp(eta);

    for (keep, 0..) |j, k| {
        g[k] += w * (v - m) * xr[j];
        for (keep, 0..) |jj, kk| h[k * q + kk] += w * m * xr[j] * xr[jj];
    }
    return m;
}
