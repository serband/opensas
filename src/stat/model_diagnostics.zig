//! One replay of the fitted design. Keep one factor workspace, even for
//! sparse fits. All returned scalar diagnostics survive the next pull.
const std = @import("std");
const design = @import("design_reader.zig");
const Factor = @import("model_inference.zig").Factor;
const Sum = @import("reg_fit.zig").Sum;
const Moments = @import("stat_aggregate.zig").Moments;
const tolerance = 64 * std.math.floatEps(f64);

pub const Row = struct {
    source_number: usize,
    eta: f64,
    mean: f64,
    residual: f64,
    pearson: f64,
    deviance: f64,
    leverage: f64,
    standardized_pearson: ?f64 = null,
    standardized_deviance: ?f64 = null,
    cookd: ?f64 = null,
    // Least squares. STUDENT equals standardized_pearson.
    residual_se: ?f64 = null,
    press_residual: ?f64 = null,
    deleted_mse: ?f64 = null,
    rstudent: ?f64 = null,
    dffits: ?f64 = null,
    covratio: ?f64 = null,
    // GLM one-step deletion statistics.
    c: ?f64 = null,
    cbar: ?f64 = null,
    difchisq: ?f64 = null,
    difdev: ?f64 = null,
    likelihood_residual: ?f64 = null,
};

pub const Summary = struct {
    rows: usize,
    n: f64,
    residual_df: f64,
    leverage_sum: f64,
    pearson: f64,
    deviance: f64,
    pearson_per_df: ?f64,
    deviance_per_df: ?f64,
    root_mse: ?f64 = null,
    r_square: ?f64 = null,
    adjusted_r_square: ?f64 = null,
    press: ?f64 = null,
};

fn finite(x: f64) !f64 {
    if (!std.math.isFinite(x)) return error.Overflow;
    return x;
}

pub const Diagnostics = struct {
    /// REG and LOGISTIC remove one expanded observation. GENMOD reports
    /// leverage for the entire physical record, including its frequency.
    pub const Mode = enum { reg, logistic, genmod };

    fit: *const design.Fit,
    rows: *design.Reader,
    mode: Mode,
    work: []f64,
    expected: ?Factor = null,
    count: usize = 0,
    complete: bool = false,
    frequency: Sum = .{},
    leverage: Sum = .{},
    pearson: Sum = .{},
    deviance: Sum = .{},
    press: ?Sum = .{},
    response: Moments = .{},
    uncorrected: Sum = .{},

    pub fn init(fit: *const design.Fit, rows: *design.Reader, mode: Mode) !Diagnostics {
        if (fit.factor == null) return error.CovarianceUnavailable;
        if (fit.design_id != rows.id or fit.beta.len != rows.width or (mode == .reg) != (fit.criterion == .sse) or
            (mode == .logistic and fit.family != .binomial_logit)) return error.SchemaMismatch;
        const work = try fit.a.alloc(f64, rows.width);
        errdefer fit.a.free(work);
        rows.rewind();
        var result = Diagnostics{ .fit = fit, .rows = rows, .mode = mode, .work = work };
        // SAS leverage uses expected information even when coefficient
        // inference uses the observed Hessian. Rebuild only on demand.
        if (fit.information == .observed and !fit.family.canonical()) {
            var info = try @import("sparse_information.zig").Information.init(fit.a, rows.width);
            errdefer info.deinit();
            try @import("stream_glm.zig").factorAt(rows, fit, .expected, &info, work);
            result.expected = .{ .sparse = info };
        }
        return result;
    }

    pub fn deinit(self: *Diagnostics) void {
        self.rows.rewind();
        if (self.expected) |*factor| factor.deinit(self.fit.a);
        self.fit.a.free(self.work);
        self.* = undefined;
    }

    /// Pass null to skip the backsolve. Otherwise supply one slot per
    /// coefficient. Non-estimable or undefined changes are missing.
    pub fn next(self: *Diagnostics, dfbetas: ?[]f64) !?Row {
        if (self.complete) return null;
        if (dfbetas) |out| if (out.len != self.work.len) return error.SchemaMismatch;
        const obs = try self.rows.nextSparse() orelse {
            if (self.count != self.fit.rows or self.frequency.total() != self.fit.n) return error.IncompleteRead;
            self.complete = true;
            return null;
        };
        if (self.count >= self.fit.rows) return error.IncompleteRead;
        const fit = self.fit;
        try fit.family.validate(obs.y, obs.trials);
        const eta = obs.linearPredictor(fit.beta);
        const adjusted = try fit.family.weighted(obs.weight);
        const point = try adjusted.family.evaluate(obs.y, obs.trials, eta);
        const mean = (try fit.family.response(eta)).mean;
        @memset(self.work, 0);
        for (obs.entries) |entry| {
            // The optional expected-information rebuild has only the
            // active columns. These are already validated training rows.
            if (self.expected != null and fit.aliased[entry.column]) continue;
            self.work[entry.column] = entry.value;
        }
        const q = if (self.expected) |*factor| try factor.project(self.work, dfbetas != null) else try fit.factor.?.project(self.work, dfbetas != null);
        const weight = if (self.mode == .genmod) obs.frequency * adjusted.weight else adjusted.weight;
        const hat = try finite(weight * point.information * q);
        if (hat > 1 + 1e-9) return error.InvalidLeverage;
        // A full-row-rank design projects each physical row to itself.
        // Sparse elimination can leave 1-h about 1e-12 for a reference
        // cell. Do not divide by that roundoff to invent deletion results.
        const h = if (fit.rows == fit.rank)
            (if (self.mode == .genmod) @as(f64, 1) else 1 / obs.frequency)
        else if (hat >= 1 - tolerance) 1 else hat;
        // A decreasing link reverses the score, not the residual.
        const signed = if (fit.family == .gamma_inverse) -point.score else point.score;
        const sign: f64 = if (signed < 0) -1 else 1;
        var d = Row{
            .source_number = obs.source_number,
            .eta = eta,
            .mean = mean,
            .residual = if (fit.family == .binomial_logit) point.score else try finite(obs.y - mean),
            .pearson = try finite(@sqrt(adjusted.weight) * signed / @sqrt(point.information)),
            .deviance = sign * try finite(@sqrt(adjusted.weight * point.deviance)),
            .leverage = h,
        };
        if (dfbetas) |out| @memset(out, std.math.nan(f64));
        if (h < 1) try self.deletion(&d, obs, point.score * adjusted.weight, dfbetas);
        self.count += 1;
        self.frequency.add(obs.frequency);
        self.leverage.add(if (self.mode == .genmod) h else obs.frequency * h);
        self.pearson.add(obs.frequency * d.pearson * d.pearson);
        self.deviance.add(obs.frequency * adjusted.weight * point.deviance);
        if (self.mode == .reg) {
            if (self.rows.plan.intercept) {
                try self.response.update(obs.y - obs.offset, obs.frequency, obs.weight);
            } else self.uncorrected.add(obs.mass() * (obs.y - obs.offset) * (obs.y - obs.offset));
            if (d.press_residual) |r| {
                if (self.press) |*sum| sum.add(obs.mass() * r * r);
            } else self.press = null;
        }
        return d;
    }

    fn deletion(self: *Diagnostics, d: *Row, obs: design.SparseRow, score: f64, dfbetas: ?[]f64) !void {
        const fit = self.fit;
        const h = d.leverage;
        const left = 1 - h;
        const rank: f64 = @floatFromInt(fit.rank);
        const phi = fit.dispersion;
        if (self.mode == .reg) {
            d.press_residual = try finite(d.residual / left);
            d.residual_se = try finite(@sqrt(phi * left / obs.weight));
        }
        if (!(phi > 0)) return;
        const scale = @sqrt(phi * left);
        const student = try finite(d.pearson / scale);
        d.standardized_pearson = student;
        d.standardized_deviance = try finite(d.deviance / scale);
        const cbar = try finite(student * student * h);
        if (rank > 0) d.cookd = try finite(cbar / (rank * left));
        var adjustment: f64 = 1;
        if (self.mode == .reg) {
            const df = fit.n - rank;
            if (df <= 1) return;
            const removed = d.pearson * d.pearson / left;
            const sse = fit.criterion.sse;
            var remaining = sse - removed;
            if (@abs(remaining) <= tolerance * (sse + removed)) remaining = 0;
            if (remaining < 0) return error.InvalidVariance;
            const deleted = remaining / (df - 1);
            d.deleted_mse = deleted;
            d.covratio = try finite(std.math.pow(f64, deleted / phi, rank) / left);
            if (deleted == 0) return;
            adjustment = @sqrt(phi / deleted);
            d.rstudent = try finite(student * adjustment);
            d.dffits = try finite(d.rstudent.? * @sqrt(h / left));
        } else {
            d.cbar = cbar;
            d.c = try finite(cbar / left);
            d.difchisq = try finite(student * student);
            d.difdev = try finite(d.deviance * d.deviance / phi + cbar);
            d.likelihood_residual = std.math.copysign(@sqrt(d.difdev.?), d.pearson);
        }
        if (dfbetas) |out| {
            const change = score / left;
            for (out, self.work, fit.se, fit.aliased) |*v, vx, se, alias| {
                if (!alias and se > 0) v.* = try finite(change * vx * adjustment / se);
            }
        }
    }

    /// EOF is required. Never publish totals for a prefix of a replay.
    pub fn summary(self: *const Diagnostics) !Summary {
        if (!self.complete) return error.IncompleteRead;
        const fit = self.fit;
        const df = fit.n - @as(f64, @floatFromInt(fit.rank));
        const pearson = try finite(self.pearson.total());
        const deviance = try finite(self.deviance.total());
        var result = Summary{
            .rows = self.count,
            .n = fit.n,
            .residual_df = df,
            .leverage_sum = try finite(self.leverage.total()),
            .pearson = pearson,
            .deviance = deviance,
            .pearson_per_df = if (df > 0) pearson / df else null,
            .deviance_per_df = if (df > 0) deviance / df else null,
        };
        if (self.mode == .reg) {
            result.root_mse = @sqrt(fit.dispersion);
            if (self.press) |sum| result.press = try finite(sum.total());
            const centered = self.rows.plan.intercept;
            const total = try finite(if (centered) self.response.css else self.uncorrected.total());
            if (total > 0) {
                const total_df = if (centered) fit.n - 1 else fit.n;
                result.r_square = try finite(1 - fit.criterion.sse / total);
                result.adjusted_r_square = try finite(1 - fit.dispersion * total_df / total);
            }
        }
        return result;
    }
};
