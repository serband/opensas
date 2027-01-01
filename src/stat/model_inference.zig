//! Parameter uncertainty, joint tests and scoring for streamed fits.
//! Retain a factor only on request. No observation data or dense inverse
//! is needed for a prediction, a covariance row or a small joint test.
const std = @import("std");
const reg = @import("reg_fit.zig");
const design = @import("design_reader.zig");
const Information = @import("sparse_information.zig").Information;
const functions = @import("../functions.zig");
const Allocator = std.mem.Allocator;

pub const Factor = union(enum) {
    qr: struct { r: []f64, scales: []f64, active: []usize },
    sparse: Information,

    pub fn captureQr(a: Allocator, qr: reg.Qr, rank: usize) !Factor {
        // Keep projections of the dropped columns for estimability checks.
        const r = try a.dupe(f64, qr.r[0 .. rank * qr.scales.len]);
        errdefer a.free(r);
        const scales = try a.dupe(f64, qr.scales);
        errdefer a.free(scales);
        return .{ .qr = .{ .r = r, .scales = scales, .active = try a.dupe(usize, qr.active[0..rank]) } };
    }

    pub fn deinit(self: *Factor, a: Allocator) void {
        switch (self.*) {
            .qr => |qr| {
                a.free(qr.r);
                a.free(qr.active);
                a.free(qr.scales);
            },
            .sparse => |*info| info.deinit(),
        }
        self.* = undefined;
    }

    /// Transform c so that the dot product of two transformed vectors
    /// is their unscaled covariance. QR uses R' z = c / scales in active
    /// order. The sparse factor uses D^(-1/2) L^(-T) c for A = L' D L.
    fn transform(self: *const Factor, v: []f64, check_aliases: bool) !void {
        switch (self.*) {
            .qr => |qr| {
                const p = v.len;
                var k: usize = 0;
                var row_scale: f64 = 0;
                for (0..p) |j| {
                    const target = v[j] / qr.scales[j];
                    row_scale = @max(row_scale, @abs(target));
                    var projection: reg.Sum = .{};
                    var magnitude = @abs(target);
                    for (0..k) |h| {
                        const term = qr.r[h * p + j] * v[h];
                        projection.add(term);
                        magnitude += @abs(term);
                    }
                    const residual = target - projection.total();
                    if (!std.math.isFinite(residual)) return error.Overflow;
                    if (k == qr.active.len or qr.active[k] != j) {
                        // An orthogonal column can leave only roundoff at an
                        // aliased zero. Scale that floor with the normalized
                        // contrast so tiny non-estimable contrasts still fail.
                        const limit = 1e-9 * magnitude + 64 * std.math.floatEps(f64) * row_scale;
                        if (check_aliases and @abs(residual) > limit) return error.NonEstimable;
                        continue;
                    }
                    // k <= j, so unread entries are never overwritten.
                    v[k] = residual / qr.r[k * p + j];
                    k += 1;
                }
                @memset(v[k..], 0);
            },
            .sparse => |*info| {
                try info.reduce(v, check_aliases);
                info.solveTranspose(v);
                for (v, info.diagonal) |*x, d| x.* /= @sqrt(d);
                info.projectJoint(v);
            },
        }
        for (v) |x| if (!std.math.isFinite(x)) return error.Overflow;
    }

    /// The squared length gives x'Vx without cancellation. When requested,
    /// apply the adjoint in place as well, yielding Vx for all DFBETAS.
    pub fn project(self: *const Factor, v: []f64, changes: bool) !f64 {
        try self.transform(v, true);
        const q = reg.dot(v, v);
        if (!std.math.isFinite(q)) return error.Overflow;
        if (changes) try self.adjoint(v);
        return q;
    }

    /// Apply the unscaled coefficient covariance to one unit vector.
    fn column(self: *const Factor, j: usize, v: []f64) !void {
        @memset(v, 0);
        v[j] = 1;
        try self.transform(v, false);
        try self.adjoint(v);
    }

    fn adjoint(self: *const Factor, v: []f64) !void {
        switch (self.*) {
            .sparse => |*info| {
                info.projectJoint(v);
                for (v, info.diagonal) |*x, d| x.* /= @sqrt(d);
                try info.solveLower(v);
            },
            .qr => |qr| {
                var k = qr.active.len;
                while (k > 0) {
                    k -= 1;
                    var sum: reg.Sum = .{};
                    for (qr.active[k + 1 ..]) |idx| sum.add(qr.r[k * v.len + idx] * v[idx]);
                    const col = qr.active[k];
                    v[col] = (v[k] - sum.total()) / qr.r[k * v.len + col];
                    if (col != k) v[k] = 0;
                }
                for (v, qr.scales) |*x, scale| {
                    x.* /= scale;
                    if (!std.math.isFinite(x.*)) return error.Overflow;
                }
            },
        }
    }
};

pub const Test = struct {
    statistic: f64,
    p_value: f64,
    df: usize,
    /// F denominator degrees of freedom, or null for a Wald chi-square.
    residual_df: ?f64,
};

pub const Contrast = struct {
    estimate: f64,
    se: f64,
    lower: f64,
    upper: f64,
    statistic: ?f64,
    p_value: ?f64,
};

pub const Prediction = struct {
    eta: f64,
    se_eta: f64,
    mean: f64,
    se_mean: f64,
    lower: f64,
    upper: f64,
    /// Individual prediction limits are available only for least squares.
    individual: ?struct { lower: f64, upper: f64 } = null,
};

pub const Inference = struct {
    fit: *const design.Fit,
    tests: design.CoefficientTests,
    work: []f64,

    pub fn init(fit: *const design.Fit, alpha: f64) !Inference {
        const tests = try fit.coefficientTests(alpha);
        if (fit.factor == null) return error.CovarianceUnavailable;
        return .{ .fit = fit, .tests = tests, .work = try fit.a.alloc(f64, fit.beta.len) };
    }

    pub fn deinit(self: *Inference) void {
        self.fit.a.free(self.work);
        self.* = undefined;
    }

    fn scaled(self: *const Inference, x: f64) !f64 {
        const y = x * self.fit.dispersion;
        if (!std.math.isFinite(y)) return error.Overflow;
        return y;
    }

    /// Covariance of a coefficient with NB2 alpha on its original scale.
    pub fn alphaCovariance(self: *Inference, i: usize) !f64 {
        const se = self.fit.alpha_se orelse return error.InvalidDispersion;
        if (i >= self.work.len) return error.InvalidColumn;
        if (self.fit.aliased[i]) return error.NonEstimable;
        const info = &self.fit.factor.?.sparse;
        if (info.joint.len == 0) return 0;
        for (self.work, info.joint, info.diagonal) |*x, u, d| x.* = u / @sqrt(d);
        try info.solveLower(self.work);
        return self.scaled(-se * self.work[i]);
    }

    /// Coefficient covariance under the fit's ordered alias convention.
    pub fn covariance(self: *Inference, i: usize, j: usize) !f64 {
        if (i >= self.work.len or j >= self.work.len) return error.InvalidColumn;
        if (self.fit.aliased[i] or self.fit.aliased[j]) return error.NonEstimable;
        try self.fit.factor.?.column(j, self.work);
        return self.scaled(self.work[i]);
    }

    /// Explicit full CovB for consumers that request it. The caller owns
    /// the row-major destination. Dropped coefficients have missing cells.
    pub fn covarianceMatrix(self: *Inference, out: []f64) !void {
        const p = self.work.len;
        if (out.len != try std.math.mul(usize, p, p)) return error.SchemaMismatch;
        for (self.fit.aliased, 0..) |alias, i| {
            if (!alias) try self.fit.factor.?.column(i, self.work);
            for (0..i + 1) |j| {
                const x = if (alias or self.fit.aliased[j]) std.math.nan(f64) else try self.scaled(self.work[j]);
                out[i * p + j] = x;
                out[j * p + i] = x;
            }
        }
    }

    /// Test L beta = nulls, with one row-major contrast per null value.
    /// Orthogonalize in covariance coordinates instead of forming and
    /// inverting L CovB L'. Repeated restrictions contribute only once.
    pub fn joint(self: *Inference, l: []const f64, nulls: []const f64) !Test {
        const p = self.work.len;
        if (nulls.len == 0 or l.len != try std.math.mul(usize, p, nulls.len)) return error.SchemaMismatch;
        if (!(self.fit.dispersion > 0)) return error.ZeroVariance;
        const a = self.fit.a;
        const max_rank = @min(self.fit.rank, nulls.len);
        const basis = try a.alloc(f64, max_rank * p);
        defer a.free(basis);
        const rhs = try a.alloc(f64, max_rank);
        defer a.free(rhs);
        var rank: usize = 0;
        for (nulls, 0..) |target, i| {
            if (!std.math.isFinite(target)) return error.InvalidNullValue;
            const row = l[i * p ..][0..p];
            for (row) |v| if (!std.math.isFinite(v)) return error.InvalidContrast;
            const estimate = reg.dot(row, self.fit.beta);
            var delta = estimate - target;
            var magnitude = @abs(target) + @abs(estimate);
            @memcpy(self.work, row);
            try self.fit.factor.?.transform(self.work, true);
            const norm = length(self.work);
            for (0..2) |_| {
                for (0..rank) |k| {
                    const q = basis[k * p ..][0..p];
                    const projection = reg.dot(q, self.work);
                    for (self.work, q) |*x, y| x.* -= projection * y;
                    const adjustment = projection * rhs[k];
                    delta -= adjustment;
                    magnitude += @abs(adjustment);
                }
            }
            const residual = length(self.work);
            if (!std.math.isFinite(norm) or !std.math.isFinite(residual) or !std.math.isFinite(delta)) return error.Overflow;
            if (residual <= 1e-10 * norm) {
                if (@abs(delta) > 1e-9 * magnitude) return error.InconsistentHypothesis;
                continue;
            }
            if (rank == max_rank) return error.Singular;
            for (basis[rank * p ..][0..p], self.work) |*x, y| x.* = y / residual;
            rhs[rank] = delta / residual;
            rank += 1;
        }
        if (rank == 0) return error.EmptyHypothesis;
        const wald = reg.dot(rhs[0..rank], rhs[0..rank]) / self.fit.dispersion;
        if (!std.math.isFinite(wald)) return error.Overflow;
        const df: f64 = @floatFromInt(rank);
        const prob = if (self.tests.df) |den|
            functions.betaI(1 / (1 + wald / den), den / 2, df / 2)
        else
            @import("logistic_fit.zig").chiTail(wald, rank);
        if (!std.math.isFinite(prob)) return error.Overflow;
        return .{
            .statistic = if (self.tests.df != null) wald / df else wald,
            .p_value = std.math.clamp(prob, 0, 1),
            .df = rank,
            .residual_df = self.tests.df,
        };
    }

    fn length(v: []const f64) f64 {
        var norm: f64 = 0;
        for (v) |x| norm = std.math.hypot(norm, x);
        return norm;
    }

    /// Linear combination on the link scale. Do not inverse-link a
    /// difference, even when reporting the means on the response scale.
    pub fn contrast(self: *Inference, row: []const f64) !Contrast {
        if (row.len != self.work.len) return error.SchemaMismatch;
        const estimate = reg.dot(row, self.fit.beta);
        @memcpy(self.work, row);
        try self.fit.factor.?.transform(self.work, true);
        const se = @sqrt(self.fit.dispersion) * length(self.work);
        const radius = self.tests.critical * se;
        if (!std.math.isFinite(estimate - radius) or !std.math.isFinite(estimate + radius)) return error.Overflow;
        const stat: ?f64 = if (se > 0) estimate / se else null;
        const prob: ?f64 = if (stat) |z| (if (self.tests.df) |df| @import("univ_inference.zig").tProbability(z, df) else 2 * @exp(functions.logStdNormTail(@abs(z)))) else null;
        if (prob) |v| if (!std.math.isFinite(v)) return error.Overflow;
        return .{ .estimate = estimate, .se = se, .lower = estimate - radius, .upper = estimate + radius, .statistic = stat, .p_value = prob };
    }

    pub fn predict(self: *Inference, x: []const f64) !Prediction {
        return self.predictWeighted(x, 1);
    }

    /// The future observation weight changes only its individual interval.
    pub fn predictWeighted(self: *Inference, x: []const f64, weight: f64) !Prediction {
        return self.predictOffset(x, weight, 0);
    }

    /// Supply the known contribution on the linear predictor scale.
    pub fn predictOffset(self: *Inference, x: []const f64, weight: f64, offset: f64) !Prediction {
        if (x.len != self.work.len) return error.SchemaMismatch;
        if (!(weight > 0) or !std.math.isFinite(weight)) return error.InvalidWeight;
        for (x) |v| if (!std.math.isFinite(v)) return error.InvalidObservation;
        @memcpy(self.work, x);
        return self.score(weight, offset);
    }

    pub fn predictSparse(self: *Inference, entries: []const design.Entry) !Prediction {
        return self.predictSparseOffset(entries, 0);
    }

    pub fn predictSparseOffset(self: *Inference, entries: []const design.Entry, offset: f64) !Prediction {
        @memset(self.work, 0);
        for (entries, 0..) |e, i| {
            if (e.column >= self.work.len or (i != 0 and entries[i - 1].column >= e.column)) return error.InvalidColumn;
            if (!std.math.isFinite(e.value)) return error.InvalidObservation;
            self.work[e.column] = e.value;
        }
        return self.score(1, offset);
    }

    fn score(self: *Inference, weight: f64, offset: f64) !Prediction {
        const eta = offset + reg.dot(self.work, self.fit.beta);
        const family = self.fit.family;
        const response = try family.response(eta);
        try self.fit.factor.?.transform(self.work, true);
        const se = @sqrt(self.fit.dispersion) * length(self.work);
        const margin = self.tests.critical * se;
        const delta = @abs(response.derivative) * se;
        if (!std.math.isFinite(delta)) return error.Overflow;
        // Intersect the linear interval with the link domain before
        // inversion. The reciprocal reverses endpoints and has no finite
        // upper bound if the interval reaches zero.
        const lo = if (family == .gamma_inverse and eta <= margin) std.math.inf(f64) else if (family == .poisson_identity and eta <= margin) 0 else (try family.response(eta - margin)).mean;
        const hi = (try family.response(eta + margin)).mean;
        var prediction = Prediction{
            .eta = eta,
            .se_eta = se,
            .mean = response.mean,
            .se_mean = delta,
            .lower = @min(lo, hi),
            .upper = @max(lo, hi),
        };
        if (self.tests.df != null) {
            const width = self.tests.critical * std.math.hypot(se, @sqrt(self.fit.dispersion / weight));
            if (!std.math.isFinite(eta - width) or !std.math.isFinite(eta + width)) return error.Overflow;
            prediction.individual = .{ .lower = eta - width, .upper = eta + width };
        }
        return prediction;
    }
};
