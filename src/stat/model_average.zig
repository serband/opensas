//! Analysis of means (ANOM). Compare each estimable LS-mean to the
//! precision-weighted average, retaining the shared model covariance.
const std = @import("std");
const margins = @import("model_margins.zig");
const Contrast = @import("model_inference.zig").Contrast;
const Result = @import("model_adjustments.zig").Result;
const tProbability = @import("univ_inference.zig").tProbability;
const Levels = []const []const margins.Level;

pub const Average = struct {
    table: *margins.Margins,
    levels: Levels,
    weights: []f64,
    center: []f64,
    effective: []f64 = &.{},

    /// Borrow the settings and margins. Require all means to be
    /// estimable so that every precision has a well-defined weight.
    pub fn init(table: *margins.Margins, levels: Levels) !Average {
        if (levels.len < 2) return error.EmptyHypothesis;
        if (table.inf.tests.df == null) return error.UnsupportedModel;
        const a = table.inf.fit.a;
        const weights = try a.alloc(f64, levels.len);
        errdefer a.free(weights);
        const center = try a.alloc(f64, table.work.len);
        errdefer a.free(center);
        @memset(center, 0);
        var smallest = std.math.inf(f64);
        for (levels, weights) |level, *se| {
            se.* = (try table.mean(level)).se_eta;
            if (!(se.* > 0)) return error.ZeroVariance;
            smallest = @min(smallest, se.*);
        }
        var sum: f64 = 0;
        for (weights) |*w| {
            const ratio = smallest / w.*;
            w.* = ratio * ratio;
            sum += w.*;
        }
        // Center relative to the first mean. The intercept and shared
        // covariate columns then cancel exactly even with unequal weights.
        for (levels, weights) |level, *w| {
            w.* /= sum;
            if (!(w.* > 0 and w.* < 1)) return error.NumericalLimit;
            try table.differenceCoefficients(level, levels[0], table.work);
            for (center, table.work) |*x, v| x.* += w.* * v;
        }
        return .{ .table = table, .levels = levels, .weights = weights, .center = center };
    }

    pub fn deinit(self: *Average) void {
        const a = self.table.inf.fit.a;
        a.free(self.effective);
        a.free(self.weights);
        a.free(self.center);
        self.* = undefined;
    }

    pub fn difference(self: *const Average, i: usize) !Contrast {
        if (i >= self.levels.len) return error.InvalidComparison;
        const table = self.table;
        try table.differenceCoefficients(self.levels[i], self.levels[0], table.work);
        for (table.work, self.center) |*v, x| v.* -= x;
        return table.inf.contrast(table.work);
    }

    fn correlated(self: *const Average) !bool {
        const a = self.table.inf.fit.a;
        const se = try a.alloc(f64, self.levels.len);
        defer a.free(se);
        for (self.levels, 0..) |left, i| {
            se[i] = (try self.table.mean(left)).se_eta;
            for (self.levels[0..i], 0..) |right, j| {
                const d = try self.table.difference(left, right);
                const cov2 = se[i] * se[i] + se[j] * se[j] - d.se * d.se;
                if (!(@abs(cov2) <= 2e-8 * se[i] * se[j])) return true;
            }
        }
        return false;
    }

    /// Borrow the average. The Hsu approximation affects the joint
    /// distribution only. Never change the estimand or its standard error.
    pub fn nelson(self: *Average) !Nelson {
        if (self.levels.len > 2 and self.effective.len == 0 and try self.correlated()) {
            const a = self.table.inf.fit.a;
            const sizes = try a.alloc(f64, self.levels.len);
            errdefer a.free(sizes);
            try @import("model_adjustments.zig").Family.effectiveSizes(self.table, self.levels, sizes);
            self.effective = sizes;
        }
        const weights = if (self.effective.len == 0) self.weights else self.effective;
        const df = self.table.inf.tests.df.?;
        var lo = self.table.inf.tests.critical;
        var hi = 2 * lo;
        if (self.levels.len == 2) return .{ .avg = self, .critical = lo };
        while (try tail(weights, hi, df) > self.table.alpha) {
            hi *= 2;
            if (!std.math.isFinite(hi)) return error.NumericalLimit;
        }
        for (0..38) |_| {
            const mid = (lo + hi) / 2;
            if (try tail(weights, mid, df) > self.table.alpha) lo = mid else hi = mid;
        }
        return .{ .avg = self, .critical = (lo + hi) / 2, .hsu = self.effective.len > 0 };
    }
};

pub const Nelson = struct {
    avg: *const Average,
    critical: f64,
    hsu: bool = false,

    pub fn difference(self: Nelson, i: usize) !Result {
        const raw = try self.avg.difference(i);
        const radius = raw.se * self.critical;
        if (!std.math.isFinite(raw.estimate + radius) or !std.math.isFinite(raw.estimate - radius)) return error.Overflow;
        const t = @abs(raw.statistic orelse return error.ZeroVariance);
        return .{
            .raw = raw,
            .adjusted_p = try tail(if (self.hsu) self.avg.effective else self.avg.weights, t, self.avg.table.inf.tests.df.?),
            .lower = raw.estimate - radius,
            .upper = raw.estimate + radius,
        };
    }
};

// Let w be the normalized precisions. Removing the weighted mean
// projects independent normals onto the plane perpendicular to sqrt(w).
// In that (k-1)-dimensional space, integrate over the uniform direction,
// with the common chi-square denominator already integrated out.
const pi: f64 = std.math.pi;
const Point = struct { x: f64, y: f64 };

const Integral = struct {
    t: f64,
    df: f64,
    points: ?[6]Point = null,
    raw: f64,

    fn value(self: Integral, angle: f64) f64 {
        const x = @cos(angle);
        if (self.points) |points| {
            // In three dimensions the polar cosine is uniform. For a
            // given azimuth the chosen contrast wins from z to 1. The
            // integral of the radial tail up to z is z * P(|T| > t/z).
            const y = @sin(angle);
            var b: f64 = 0;
            for (points) |p| b = @max(b, x * p.x + y * p.y);
            if (b == 0) return self.raw;
            const z = b / @sqrt(1 + b * b);
            return self.raw - z * tProbability(self.t / z, self.df);
        }
        // In two dimensions the squared radius divided by 2 has
        // an F(2,df) distribution after studentization.
        const v = self.t / x;
        return @exp(-0.5 * self.df * std.math.log1p(v * v / self.df));
    }

    fn gauss(self: Integral, left: f64, right: f64) f64 {
        const nodes = [_]f64{ 0.1834346424956498, 0.525532409916329, 0.7966664774136267, 0.9602898564975363 };
        const weights = [_]f64{ 0.362683783378362, 0.3137066458778873, 0.2223810344533745, 0.1012285362903763 };
        const mid = (left + right) / 2;
        const half = (right - left) / 2;
        var sum: f64 = 0;
        for (nodes, weights) |node, w| {
            const h = half * node;
            sum += w * (self.value(mid - h) + self.value(mid + h));
        }
        return half * sum;
    }

    fn integrate(self: Integral, l: f64, r: f64, whole: f64, depth: usize) !f64 {
        const mid = (l + r) / 2;
        const a = self.gauss(l, mid);
        const b = self.gauss(mid, r);
        if (@abs((a + b) - whole) <= 1e-10 * (r - l) * self.raw) return a + b;
        if (depth >= 12) return error.NumericalLimit;
        return try self.integrate(l, mid, a, depth + 1) + try self.integrate(mid, r, b, depth + 1);
    }

    fn area(self: Integral, l: f64, r: f64) !f64 {
        return self.integrate(l, r, self.gauss(l, r), 0);
    }
};

fn tail(w: []const f64, t: f64, df: f64) !f64 {
    const raw = tProbability(t, df);
    if (!std.math.isFinite(raw)) return error.NumericalLimit;
    if (w.len == 2 or raw == 0 or t == 0) return raw;
    if (w.len > 4) {
        const law = @import("model_maximum.zig").Distribution{ .nelson = w };
        const p = try law.tail(t, df);
        return std.math.clamp(p, raw, @min(1, raw * @as(f64, @floatFromInt(w.len))));
    }
    var integral = Integral{ .t = t, .df = df, .raw = raw };
    var p: f64 = 0;
    if (w.len == 3) {
        // Each gap between adjacent unoriented axes is bisected at
        // the point where their absolute projections are equal.
        for (0..3) |i| {
            const gap = std.math.atan2(@sqrt(w[i]), @sqrt(w[(i + 1) % 3] * w[(i + 2) % 3]));
            p += 2 / pi * try integral.area(0, gap / 2);
        }
    } else {
        for (0..4) |i| {
            // Project the other three axes into the tangent plane of
            // axis i. Both signs compete for the largest absolute t.
            var v: [3]f64 = undefined;
            for (0..3) |j| v[j] = w[(i + j + 1) % 4];
            var points: [6]Point = undefined;
            for (v, 0..) |mass, j| {
                const h = @sqrt(mass * w[i] / ((1 - mass) * (1 - w[i])));
                if (!(h < 1)) return error.NumericalLimit;
                const scale = @sqrt((1 - h) / (1 + h));
                const angle: f64 = if (j == 0) 0 else std.math.atan2(@sqrt(v[3 - j] * (1 - w[i])), -@sqrt(v[0] * mass));
                const x = @cos(angle);
                const y = if (j == 2) -@sin(angle) else @sin(angle);
                points[j] = .{ .x = scale * x, .y = scale * y };
                points[3 + j] = .{ .x = -x / scale, .y = -y / scale };
            }
            integral.points = points;
            // Split the circle wherever two linear projections tie.
            // No discontinuity of the derivative inside a panel.
            var cuts: [32]f64 = undefined;
            cuts[0] = 0;
            cuts[1] = 2 * pi;
            var k: usize = 2;
            for (points, 0..) |a, j| {
                for (points[0..j]) |b| {
                    const angle = @mod(std.math.atan2(a.x - b.x, b.y - a.y), pi);
                    cuts[k] = angle;
                    cuts[k + 1] = angle + pi;
                    k += 2;
                }
            }
            std.mem.sort(f64, &cuts, {}, std.sort.asc(f64));
            for (cuts[0..31], cuts[1..]) |l, r| {
                if (r > l) p += try integral.area(l, r) / (2 * pi);
            }
        }
    }
    const upper = @min(1, raw * @as(f64, @floatFromInt(w.len)));
    if (!std.math.isFinite(p) or p < raw * (1 - 1e-8) or p > upper * (1 + 1e-8)) return error.NumericalLimit;
    return std.math.clamp(p, raw, upper);
}

test "model adjustments average with imbalanced weights is invariant to order and respects the union bound" {
    const a = [_]f64{ 0.001, 0.08, 0.02, 0.899 };
    const b = [_]f64{ 0.02, 0.08, 0.899, 0.001 };
    for ([_]f64{ 1, 17, 400 }) |df| {
        var previous: f64 = 1;
        for ([_]f64{ 0, 0.01, 1.5, 3, 8 }) |t| {
            const p = try tail(&a, t, df);
            const raw = tProbability(t, df);
            try std.testing.expect(p <= previous and p >= raw and p <= 4 * raw);
            try std.testing.expectApproxEqRel(p, try tail(&b, t, df), 1e-9);
            previous = p;
        }
    }
}
