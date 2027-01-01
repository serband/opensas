//! Shared model reader, fit results and ordered QR reduction.
//! Sparse GLM consumers borrow entries directly from design_rows.
const std = @import("std");
const reg = @import("reg_fit.zig");
const univ = @import("univ_inference.zig");
const model = @import("model_inference.zig");
pub const Inference = model.Inference;
pub const likelihood_stats = @import("model_likelihood.zig");
pub const Diagnostics = @import("model_diagnostics.zig").Diagnostics;
const functions = @import("../functions.zig");
const design_rows = @import("design_rows.zig");
pub const Reader = design_rows.Reader;
pub const Plan = design_rows.Plan;
pub const Row = design_rows.Row;
pub const SparseRow = design_rows.SparseRow;
pub const Entry = design_rows.Entry;
pub const Effect = design_rows.Effect;
pub const Interaction = design_rows.Interaction;

pub const Fit = struct {
    a: std.mem.Allocator,
    beta: []f64,
    aliased: []bool,
    se: []f64,
    rows: usize = 0,
    trials: ?f64 = null,
    deviance: ?f64 = null,
    dispersion: f64 = 1,
    family: @import("glm_family.zig").Family = .gaussian_identity,
    factor: ?model.Factor = null,
    information: likelihood_stats.Information = .expected,
    likelihood: ?likelihood_stats.Likelihood = null,
    design_id: ?usize = null,
    information_entries: usize = 0,
    n: f64 = 0,
    rank: usize = 0,
    iterations: usize = 0,
    criterion: union(enum) { sse: f64, pearson: f64 } = undefined,

    pub fn init(a: std.mem.Allocator, p: usize) !Fit {
        const beta = try a.alloc(f64, p);
        errdefer a.free(beta);
        const aliases = try a.alloc(bool, p);
        errdefer a.free(aliases);
        const se = try a.alloc(f64, p);
        @memset(beta, 0);
        @memset(se, std.math.nan(f64));
        return .{ .a = a, .beta = beta, .aliased = aliases, .se = se };
    }

    pub fn deinit(self: *Fit) void {
        if (self.factor) |*factor| factor.deinit(self.a);
        self.a.free(self.beta);
        self.a.free(self.aliased);
        self.a.free(self.se);
        self.* = undefined;
    }

    pub fn criteria(self: *const Fit, convention: likelihood_stats.Convention) !likelihood_stats.Criteria {
        const stats = self.likelihood orelse return error.LikelihoodUnavailable;
        return stats.criteria(self, convention);
    }

    /// Borrow this fit and compute the common critical value only once.
    /// OLS uses residual degrees of freedom including FREQ. Fisher scoring
    /// uses asymptotic normal limits on the linear predictor scale.
    pub fn coefficientTests(self: *const Fit, alpha: f64) !CoefficientTests {
        const tail = alpha / 2;
        if (!(tail > 0 and alpha < 1)) return error.InvalidAlpha;
        const df: ?f64 = switch (self.criterion) {
            .sse => self.n - @as(f64, @floatFromInt(self.rank)),
            .pearson => null,
        };
        const critical = if (df) |d| blk: {
            if (!(d > 0)) return error.NoResidualDegrees;
            break :blk -univ.tQuantile(tail, d);
        } else -(functions.distQuantile(.normal, tail, &.{}) orelse return error.InvalidAlpha);
        if (!(critical > 0) or !std.math.isFinite(critical)) return error.InvalidAlpha;
        return .{ .fit = self, .df = df, .critical = critical };
    }

    /// The workspace borrows this fit and reuses its memory across scores.
    pub fn inference(self: *const Fit, alpha: f64) !Inference {
        return Inference.init(self, alpha);
    }

    /// Replay the training design, preserving source numbers and FREQ.
    pub fn diagnostics(self: *const Fit, rows: *Reader, mode: Diagnostics.Mode) !Diagnostics {
        return Diagnostics.init(self, rows, mode);
    }
};

pub const CoefficientTests = struct {
    fit: *const Fit,
    /// Null denotes a normal Wald test. Otherwise use Student's t.
    df: ?f64,
    critical: f64,

    pub const Result = struct {
        statistic: f64,
        p_value: f64,
        lower: f64,
        upper: f64,
    };

    /// Two-sided test and pointwise confidence limits, without allocating
    /// or rereading observations. Non-estimable effects have no test.
    pub fn coefficient(self: CoefficientTests, index: usize, null_value: f64) !?Result {
        if (index >= self.fit.beta.len) return error.InvalidColumn;
        if (!std.math.isFinite(null_value)) return error.InvalidNullValue;
        const b = self.fit.beta[index];
        const se = self.fit.se[index];
        if (self.fit.aliased[index] or !std.math.isFinite(b) or !(se > 0) or !std.math.isFinite(se)) return null;
        const statistic = (b - null_value) / se;
        const margin = se * self.critical;
        if (!std.math.isFinite(statistic) or !std.math.isFinite(b - margin) or !std.math.isFinite(b + margin)) return error.Overflow;
        const p = if (self.df) |df|
            univ.tProbability(statistic, df)
        else
            2 * @exp(functions.logStdNormTail(@abs(statistic)));
        if (!std.math.isFinite(p)) return error.Overflow;
        return .{ .statistic = statistic, .p_value = @min(1, p), .lower = b - margin, .upper = b + margin };
    }
};

/// Update the triangular factor of [sqrt(W)X, sqrt(W)y] in place. Residual
/// diagnostics come from a second pass over the original observations.
fn rotate(r: []f64, z: []f64, x: []f64, response: f64) !void {
    const p = x.len;
    var y = response;
    for (0..p) |j| {
        if (x[j] == 0) continue;
        const top = r[j * p ..][0..p];
        const norm = std.math.hypot(top[j], x[j]);
        if (!std.math.isFinite(norm)) return error.Overflow;
        const c = top[j] / norm;
        const s = x[j] / norm;
        top[j] = norm;
        for (j + 1..p) |k| {
            const old = top[k];
            top[k] = c * old + s * x[k];
            x[k] = c * x[k] - s * old;
        }
        const old = z[j];
        z[j] = c * old + s * y;
        y = c * y - s * old;
    }
}

/// Solve the reduced p-by-p system with REG's ordered, scaled QR. This
/// preserves the first-independent-column rule even for interior aliases.
pub fn leastSquares(reader: *Reader) !Fit {
    return leastSquaresWithOptions(reader, .{});
}

pub fn leastSquaresWithOptions(reader: *Reader, opts: struct { covariance: bool = false }) !Fit {
    if (reader.plan.trials != null) return error.SchemaMismatch;
    const p = reader.width;
    const pp = try std.math.mul(usize, p, p);
    const a = reader.budget.allocator();
    var fit = try Fit.init(a, p);
    errdefer fit.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const r = try tmp.alloc(f64, pp);
    const z = try tmp.alloc(f64, p);
    const ones = try tmp.alloc(f64, p);
    const qr = try reg.Qr.init(tmp, p, p);
    @memset(r, 0);
    @memset(z, 0);
    @memset(ones, 1);
    try reader.ensureDense();
    reader.rewind();
    defer reader.rewind();
    var frequency: reg.Sum = .{};
    var likelihood = likelihood_stats.Accumulator{};
    while (try reader.next()) |row| {
        fit.rows += 1;
        frequency.add(row.frequency);
        likelihood.add(.gaussian_identity, row.y, 1, row.frequency, row.weight);
        const scale = @sqrt(row.mass());
        for (reader.x) |*v| v.* *= scale;
        try rotate(r, z, reader.x, row.y * scale);
    }
    if (fit.rows == 0) return error.NoObservations;
    fit.n = frequency.total();
    if (!std.math.isFinite(fit.n)) return error.Overflow;
    fit.rank = try qr.solve(r, z, ones, fit.rows, fit.beta, fit.aliased);
    reader.rewind();
    var residual: reg.Sum = .{};
    var seen: usize = 0;
    while (try reader.next()) |row| {
        const e = @sqrt(row.mass()) * (row.y - reg.dot(row.x, fit.beta));
        residual.add(e * e);
        seen += 1;
    }
    if (seen != fit.rows) return error.IncompleteRead;
    const sse = residual.total();
    if (!std.math.isFinite(sse)) return error.Overflow;
    fit.criterion = .{ .sse = sse };
    fit.likelihood = try likelihood.finish(reader, &fit, .maximum_likelihood);
    const df = fit.n - @as(f64, @floatFromInt(fit.rank));
    if (df > 0) {
        fit.dispersion = sse / df;
        if (opts.covariance) {
            fit.factor = try model.Factor.captureQr(a, qr, fit.rank);
            fit.design_id = reader.id;
        }
        // Diagonal of inv(R) inv(R)' via R' v = e_j.
        for (0..fit.rank) |j| {
            const col = qr.active[j];
            @memset(z, 0);
            for (j..fit.rank) |k| {
                var rhs: f64 = if (k == j) 1 else 0;
                const index = qr.active[k];
                for (j..k) |h| rhs -= qr.r[h * p + index] * z[h];
                z[k] = rhs / qr.r[k * p + index];
            }
            fit.se[col] = @sqrt((sse / df) * reg.dot(z, z)) / qr.scales[col];
            if (!std.math.isFinite(fit.se[col])) return error.Overflow;
        }
    }
    return fit;
}

/// Keep HPGENSELECT's design-order alias policy for the existing adapter.
pub fn poissonLog(reader: *Reader, max_iterations: usize) !Fit {
    return @import("stream_glm.zig").fit(reader, .{
        .family = .poisson_log,
        .max_iterations = max_iterations,
        .rank_policy = .hpgenselect,
        .tolerance = @import("poisson_fit.zig").tolerance,
    });
}
