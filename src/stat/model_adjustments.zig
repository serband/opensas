//! Simultaneous comparisons of estimated marginal means.
//! Borrow margins and settings. Only step-down inference stores a row
//! per estimable comparison. Never retain training observations.
const std = @import("std");
const reg = @import("reg_fit.zig");
const margins = @import("model_margins.zig");
const Contrast = @import("model_inference.zig").Contrast;
const sim = @import("model_simulation.zig");
const maximum = @import("model_maximum.zig");

pub const Average = @import("model_average.zig").Average;
pub const Method = enum { none, bon, sidak, scheffe, tukey, dunnett, smm, simulate };
/// CONTROLU tests treatment > control. CONTROLL tests treatment < control.
/// The alternative is fixed even when the requested difference is reversed.
pub const Side = enum { two_sided, upper, lower };
pub const Options = struct {
    method: Method,
    control: ?usize = null,
    side: Side = .two_sided,
    stepdown: bool = false,
    samples: usize = 10000,
    seed: u64 = 94,
};
pub const Result = struct {
    raw: Contrast,
    adjusted_p: ?f64,
    lower: f64,
    upper: f64,
};

// Scheffe needs the actual rank of estimable contrast rows. Store
// only independent rows, using two passes to handle near dependence.
const Basis = struct {
    data: std.ArrayList(f64) = .empty,
    rank: usize = 0,

    fn add(self: *Basis, a: std.mem.Allocator, work: []f64) !void {
        const norm = @sqrt(reg.dot(work, work));
        for (0..2) |_| {
            for (0..self.rank) |i| {
                const q = self.data.items[i * work.len ..][0..work.len];
                const c = reg.dot(q, work);
                for (work, q) |*x, y| x.* -= c * y;
            }
        }
        const r = @sqrt(reg.dot(work, work));
        if (!std.math.isFinite(r) or !std.math.isFinite(norm)) return error.Overflow;
        if (r <= 1e-10 * norm) return;
        for (work) |*x| x.* /= r;
        try self.data.appendSlice(a, work);
        self.rank += 1;
    }
};

const Levels = []const []const margins.Level;

fn score(z: f64, dir: f64) f64 {
    return if (dir == 0) @abs(z) else dir * z;
}

fn pointP(raw: Contrast, dir: f64) f64 {
    const p = raw.p_value.?;
    if (dir == 0) return p;
    return if (dir * raw.statistic.? >= 0) p / 2 else 1 - p / 2;
}

const Step = struct {
    left: usize,
    right: usize,
    index: usize,
    score: f64,
    raw: f64,
    adjusted: f64 = 0,

    fn less(_: void, x: Step, y: Step) bool {
        return if (x.score == y.score) x.index < y.index else x.score < y.score;
    }

    fn tied(x: Step, y: Step) bool {
        return x.score == y.score or @abs(x.score - y.score) <= 64 * std.math.floatEps(f64) * @max(1, @abs(x.score));
    }

    fn pairLess(_: void, x: Step, y: Step) bool {
        const i = @min(x.left, x.right);
        const j = @min(y.left, y.right);
        return if (i == j) @max(x.left, x.right) < @max(y.left, y.right) else i < j;
    }

    fn lookup(rows: []const Step, i: usize, j: usize) !f64 {
        const key = Step{ .left = i, .right = j, .index = 0, .score = 0, .raw = 0 };
        var lo: usize = 0;
        var hi = rows.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (pairLess({}, rows[mid], key)) lo = mid + 1 else hi = mid;
        }
        if (lo == rows.len or pairLess({}, key, rows[lo])) return error.InvalidComparison;
        return rows[lo].adjusted;
    }
};

// Tukey compares ranges within the connected sets of remaining pairs.
const Components = struct {
    parent: []usize,
    sizes: []usize,

    fn root(self: Components, i: usize) usize {
        var r = i;
        while (self.parent[r] != r) r = self.parent[r];
        return r;
    }

    fn join(self: Components, i: usize, j: usize) void {
        const x = self.root(i);
        const y = self.root(j);
        if (x == y) return;
        const big, const small = if (self.sizes[x] >= self.sizes[y]) .{ x, y } else .{ y, x };
        self.parent[small] = big;
        self.sizes[big] += self.sizes[small];
        self.sizes[small] = 0;
    }
};

pub const Family = struct {
    table: *margins.Margins,
    levels: Levels,
    options: Options,
    count: usize = 0,
    rank: usize = 0,
    participating: usize = 0,
    critical: f64 = 0,
    loadings: []f64 = &.{},
    /// True only when the control correlations require the Hsu approximation.
    dunnett_hsu: bool = false,
    maxima: []f64 = &.{},
    steps: std.ArrayList(Step) = .empty,

    pub fn init(table: *margins.Margins, levels: Levels, opts: Options) !Family {
        if (levels.len < 2) return error.EmptyHypothesis;
        if (opts.stepdown and opts.method == .none) return error.InvalidAdjustment;
        if (opts.control) |c| {
            if (c >= levels.len or opts.method == .tukey) return error.InvalidControl;
        } else if (opts.method == .dunnett or opts.side != .two_sided) return error.InvalidControl;
        const a = table.inf.fit.a;
        var family = Family{ .table = table, .levels = levels, .options = opts };
        errdefer family.deinit();
        if (opts.method == .simulate and levels.len > 2) {
            if (@as(f64, @floatFromInt(opts.samples)) * table.alpha < 1) return error.InsufficientSamples;
            family.maxima = try a.alloc(f64, opts.samples);
            @memset(family.maxima, -std.math.inf(f64));
        }
        var basis: Basis = .{};
        defer basis.data.deinit(a);
        const member = try a.alloc(bool, levels.len);
        defer a.free(member);
        @memset(member, false);
        for (levels, 0..) |left, i| {
            const begin = opts.control orelse (i + 1);
            const end = if (opts.control != null) begin + 1 else levels.len;
            for (begin..end) |j| {
                if (i == j) continue;
                const diff = family.contrast(left, levels[j]) catch |err| switch (err) {
                    error.NonEstimable => continue,
                    else => return err,
                };
                if (diff.statistic == null) continue;
                member[i] = true;
                member[j] = true;
                family.count = try std.math.add(usize, family.count, 1);
                if (opts.stepdown) {
                    const dir = family.direction(i);
                    try family.steps.append(a, .{
                        .left = i,
                        .right = j,
                        .index = family.count - 1,
                        .score = score(diff.statistic.?, dir),
                        .raw = pointP(diff, dir),
                    });
                } else {
                    if (opts.method == .scheffe) try basis.add(a, table.work);
                    if (family.maxima.len > 0) try family.simulateRow();
                }
            }
        }
        if (family.count == 0) return error.EmptyHypothesis;
        family.rank = basis.rank;
        family.participating = std.mem.countScalar(bool, member, true);
        if (opts.method == .tukey and (try std.math.mul(usize, family.participating, family.participating - 1)) / 2 != family.count)
            return error.IncompleteFamily;
        if (opts.method == .dunnett and family.count > 1) family.loadings = try family.controlLoadings(member);
        if (opts.stepdown) try family.stepdown();
        family.critical = try family.quantile();
        return family;
    }

    // Keep the current linear row for rank and simulation calculations.
    fn contrast(self: *const Family, left: []const margins.Level, right: []const margins.Level) !Contrast {
        const table = self.table;
        try table.differenceCoefficients(left, right, table.work);
        return table.inf.contrast(table.work);
    }

    pub fn deinit(self: *Family) void {
        self.steps.deinit(self.table.inf.fit.a);
        self.table.inf.fit.a.free(self.maxima);
        self.table.inf.fit.a.free(self.loadings);
        self.* = undefined;
    }

    pub fn difference(self: *const Family, i: usize, j: usize) !Result {
        if (i >= self.levels.len or j >= self.levels.len or i == j) return error.InvalidComparison;
        if (self.options.control) |c| if (i != c and j != c) return error.InvalidControl;
        var raw = try self.table.difference(self.levels[i], self.levels[j]);
        const dir = self.direction(i);
        const radius = raw.se * self.critical;
        if (!std.math.isFinite(raw.estimate + radius) or !std.math.isFinite(raw.estimate - radius)) return error.Overflow;
        var adjusted: ?f64 = null;
        if (raw.statistic) |z| {
            raw.p_value = pointP(raw, dir);
            adjusted = if (self.options.stepdown)
                try Step.lookup(self.steps.items, i, j)
            else
                try self.probability(score(z, dir), raw.p_value.?);
        }
        if (dir != 0) {
            const width = raw.se * try self.criticalAt(self.table.alpha);
            raw.lower = if (dir > 0) raw.estimate - width else -std.math.inf(f64);
            raw.upper = if (dir < 0) raw.estimate + width else std.math.inf(f64);
        }
        return .{
            .raw = raw,
            .adjusted_p = adjusted,
            .lower = if (dir < 0) -std.math.inf(f64) else raw.estimate - radius,
            .upper = if (dir > 0) std.math.inf(f64) else raw.estimate + radius,
        };
    }

    fn direction(self: *const Family, left: usize) f64 {
        if (self.options.side == .two_sided) return 0;
        const reverse = left == self.options.control.?;
        return if (reverse == (self.options.side == .lower)) 1 else -1;
    }

    fn simulateRow(self: *const Family) !void {
        const dir: f64 = switch (self.options.side) {
            .two_sided => 0,
            .lower => -1,
            .upper => 1,
        };
        try sim.updateSigned(self.maxima, self.options.seed, self.table.inf.tests.df, &self.table.inf.fit.factor.?, self.table.work, dir);
    }

    fn criticalAt(self: *const Family, alpha: f64) !f64 {
        const fit = self.table.inf.fit;
        const df = self.table.inf.tests.df;
        if (self.options.side == .two_sided) return (try fit.testsWithDenominator(alpha, df)).critical;
        if (alpha == 0.5) return 0;
        const c = (try fit.testsWithDenominator(2 * @min(alpha, 1 - alpha), df)).critical;
        return if (alpha < 0.5) c else -c;
    }

    fn distribution(self: *const Family) maximum.Distribution {
        return switch (self.options.method) {
            .smm => .{ .smm = self.count },
            .tukey => .{ .tukey = self.participating },
            .dunnett => self.dunnettLaw(self.loadings),
            else => unreachable,
        };
    }

    fn dunnettLaw(self: *const Family, loads: []const f64) maximum.Distribution {
        return if (self.options.side == .two_sided) .{ .dunnett = loads } else .{ .dunnett_upper = loads };
    }

    fn probability(self: *const Family, t: f64, raw: f64) !f64 {
        if (self.count == 1 or self.options.method == .none) return raw;
        // SMM and Scheffe retain their two-sided critical value.
        // The opposite direction cannot reject a one-sided null.
        if ((self.options.method == .smm or self.options.method == .scheffe) and t <= 0) return 1;
        const m: f64 = @floatFromInt(self.count);
        const df = self.table.inf.tests.df;
        const adjusted = switch (self.options.method) {
            .none => unreachable,
            .bon => @min(1, m * raw),
            .simulate => sim.probability(self.maxima, t),
            .sidak => if (raw == 1) 1 else -std.math.expm1(m * std.math.log1p(-raw)),
            .scheffe => if (df) |d| try @import("glm_scheffe.zig").probability(t, d, self.rank) else @import("logistic_fit.zig").chiTail(t * t, self.rank),
            .tukey, .smm, .dunnett => try self.distribution().tail(t, df),
        };
        if (!std.math.isFinite(adjusted)) return error.Overflow;
        return std.math.clamp(adjusted, raw, 1);
    }

    // Build subsets from least to most significant. Each new pair
    // extends the same simulation draws, rank basis or range partition.
    // Apply the running maximum in the opposite order. Confidence
    // limits always use the original family.
    fn stepdown(self: *Family) !void {
        const rows = self.steps.items;
        std.mem.sort(Step, rows, {}, Step.less);
        const a = self.table.inf.fit.a;
        const method = self.options.method;
        const loads = try a.alloc(f64, self.loadings.len);
        defer a.free(loads);
        const n = if (method == .tukey) self.levels.len else 0;
        const parent = try a.alloc(usize, n);
        defer a.free(parent);
        const sizes = try a.alloc(usize, n);
        defer a.free(sizes);
        for (parent, 0..) |*p, i| p.* = i;
        @memset(sizes, 1);
        const parts = Components{ .parent = parent, .sizes = sizes };
        var basis: Basis = .{};
        defer basis.data.deinit(a);

        var begin: usize = 0;
        while (begin < rows.len) {
            var end = begin + 1;
            while (end < rows.len and rows[begin].tied(rows[end])) end += 1;
            for (rows[begin..end], begin..) |item, i| {
                switch (method) {
                    .simulate, .scheffe => {
                        try self.table.differenceCoefficients(self.levels[item.left], self.levels[item.right], self.table.work);
                        if (method == .scheffe) try basis.add(a, self.table.work) else if (self.maxima.len > 0) try self.simulateRow();
                    },
                    .tukey => parts.join(item.left, item.right),
                    .dunnett => if (loads.len > 0) {
                        loads[i] = self.loadings[item.index];
                    },
                    else => {},
                }
            }
            const item = rows[begin];
            var subset = self.*;
            subset.count = end;
            subset.rank = basis.rank;
            if (loads.len > 0) subset.loadings = loads[0..end];
            const p = if (end == 1) item.raw else switch (method) {
                .simulate => blk: {
                    // Sorting in place here would destroy alignment for
                    // the next pair. Quantile sorts only after the last.
                    var hits: usize = 0;
                    for (self.maxima) |v| hits += @intFromBool(v >= item.score);
                    break :blk @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(self.maxima.len));
                },
                .tukey => try (maximum.Distribution{ .ranges = sizes }).tail(item.score, self.table.inf.tests.df),
                else => try subset.probability(item.score, item.raw),
            };
            for (rows[begin..end]) |*row| row.adjusted = @max(p, item.raw);
            begin = end;
        }
        self.rank = basis.rank;
        var floor: f64 = 0;
        var i = rows.len;
        while (i > 0) {
            i -= 1;
            floor = @max(floor, rows[i].adjusted);
            rows[i].adjusted = floor;
        }
        std.mem.sort(Step, rows, {}, Step.pairLess);
    }

    fn quantile(self: *const Family) !f64 {
        const original = if (self.count > 1 and (self.options.method == .smm or self.options.method == .scheffe))
            self.table.inf.tests.critical
        else
            try self.criticalAt(self.table.alpha);
        if (self.count == 1 or self.options.method == .none) return original;
        const m: f64 = @floatFromInt(self.count);
        const df = self.table.inf.tests.df;
        const alpha = self.table.alpha;
        switch (self.options.method) {
            .simulate => return @max(original, sim.critical(self.maxima, alpha)),
            .bon, .sidak => {
                const tail = if (self.options.method == .bon) alpha / m else -std.math.expm1(std.math.log1p(-alpha) / m);
                return self.criticalAt(tail);
            },
            .scheffe => if (df) |d| return @import("glm_scheffe.zig").critical(d, alpha, self.rank),
            else => {},
        }
        var lo = original;
        var hi = @max(1, lo * 2);
        while (try self.probability(hi, 0) > alpha) {
            hi *= 2;
            if (!std.math.isFinite(hi)) return error.NumericalLimit;
        }
        for (0..38) |_| {
            const mid = (hi + lo) / 2;
            if (try self.probability(mid, 0) > alpha) lo = mid else hi = mid;
        }
        return (hi + lo) / 2;
    }

    /// Recover relative sample sizes from first-level control differences.
    /// For independent means loading^2 = n_i / (n_i + n_control).
    /// Use the same fitted factor as Dunnett for correlated settings.
    pub fn effectiveSizes(table: *margins.Margins, levels: Levels, out: []f64) !void {
        if (levels.len < 3 or levels.len != out.len) return error.InvalidComparison;
        const a = table.inf.fit.a;
        var control = Family{ .table = table, .levels = levels, .options = .{ .method = .dunnett, .control = 0 }, .count = levels.len - 1 };
        const member = try a.alloc(bool, levels.len);
        defer a.free(member);
        @memset(member, true);
        const loadings = try control.controlLoadings(member);
        defer a.free(loadings);
        out[0] = 1;
        var sum: f64 = 1;
        for (out[1..], loadings) |*w, l| {
            const sq = l * l;
            w.* = sq / (1 - sq);
            sum += w.*;
        }
        for (out) |*w| {
            w.* /= sum;
            if (!(w.* > 0 and w.* < 1)) return error.UnsupportedCorrelation;
        }
    }

    // For a shared control, recover Corr(Di,Dj) = li*lj from the
    // three pair variances. Verify every pair, including for adjusted
    // means, before using one-factor integration.
    fn controlLoadings(self: *Family, member: []const bool) ![]f64 {
        const a = self.table.inf.fit.a;
        const c = self.options.control.?;
        const n = self.count;
        const ids = try a.alloc(usize, n);
        defer a.free(ids);
        const se = try a.alloc(f64, n);
        defer a.free(se);
        const out = try a.alloc(f64, n);
        errdefer a.free(out);
        var k: usize = 0;
        for (member, 0..) |used, i| {
            if (!used or i == c) continue;
            ids[k] = i;
            se[k] = (try self.table.difference(self.levels[i], self.levels[c])).se;
            k += 1;
        }
        if (try self.exactLoadings(ids, se, out)) return out;

        // Only the approximate path needs a square workspace. Recomputing
        // every fitted contrast on each solver iteration is expensive.
        const r = try a.alloc(f64, try std.math.mul(usize, n, n));
        defer a.free(r);
        for (0..n) |i| {
            r[i * n + i] = 0;
            for (i + 1..n) |j| {
                const corr = try self.correlation(ids, se, i, j);
                r[i * n + j] = corr;
                r[j * n + i] = corr;
            }
        }
        self.dunnett_hsu = try fitFactor(r, out);
        return out;
    }

    fn exactLoadings(self: *const Family, ids: []const usize, se: []const f64, out: []f64) !bool {
        const n = ids.len;
        const first = try self.correlation(ids, se, 0, 1);
        if (n == 2) {
            out[0] = @sqrt(@abs(first));
            out[1] = std.math.copysign(out[0], first);
            return true;
        }
        const second = try self.correlation(ids, se, 0, 2);
        const third = try self.correlation(ids, se, 1, 2);
        if (third == 0) return false;
        const sq = first * second / third;
        if (!(sq > 0 and sq < 1)) return false;
        out[0] = @sqrt(sq);
        for (1..n) |i| {
            out[i] = (try self.correlation(ids, se, 0, i)) / out[0];
            if (!(@abs(out[i]) < 1)) return false;
        }
        for (1..n) |i| {
            for (i + 1..n) |j| {
                const corr = try self.correlation(ids, se, i, j);
                if (@abs(corr - out[i] * out[j]) > 1e-8) return false;
            }
        }
        return true;
    }

    fn correlation(self: *const Family, ids: []const usize, se: []const f64, i: usize, j: usize) !f64 {
        const d = try self.table.difference(self.levels[ids[i]], self.levels[ids[j]]);
        const corr = (se[i] * se[i] + se[j] * se[j] - d.se * d.se) / (2 * se[i] * se[j]);
        if (!(@abs(corr) < 1)) return error.UnsupportedCorrelation;
        return corr;
    }
};

// Minimize sum(i < j) (Rij - li*lj)^2 by solving for each loading in
// turn. Seed from the strongest pair so negative correlations and zero
// rows need no special sign convention. The diagonal is not fitted.
fn fitFactor(r: []const f64, out: []f64) !bool {
    const n = out.len;
    var anchor: usize = 0;
    var peak: f64 = 0;
    for (r, 0..) |corr, k| {
        if (@abs(corr) > peak) {
            peak = @abs(corr);
            anchor = k / n;
        }
    }
    if (peak == 0) {
        @memset(out, 0);
        return false;
    }
    for (out, 0..) |*v, i| v.* = if (i == anchor) @sqrt(peak) else r[anchor * n + i] / @sqrt(peak);
    for (0..1024) |_| {
        var delta: f64 = 0;
        for (out, 0..) |*v, i| {
            var num: f64 = 0;
            var den: f64 = 0;
            for (out, 0..) |other, j| {
                if (i == j) continue;
                num += r[i * n + j] * other;
                den += other * other;
            }
            if (!(den > 0)) return error.UnsupportedCorrelation;
            const next = std.math.clamp(num / den, -1, 1);
            delta = @max(delta, @abs(next - v.*));
            v.* = next;
        }
        if (delta < 1e-12) {
            var approx = false;
            for (out, 0..) |v, i| {
                if (!(@abs(v) < 1)) return error.UnsupportedCorrelation;
                for (0..i) |j| {
                    if (@abs(r[i * n + j] - v * out[j]) > 1e-8) approx = true;
                }
            }
            return approx;
        }
    }
    return error.NoConvergence;
}

test "model adjustments independent and signed control correlations, singular factor rejected" {
    const t = std.testing;
    var out: [3]f64 = undefined;
    try t.expect(!try fitFactor(&(@as([9]f64, @splat(0))), &out));
    try t.expectEqualSlices(f64, &.{ 0, 0, 0 }, &out);
    try t.expect(!try fitFactor(&.{ 0, 0, 0, 0, 0, -0.25, 0, -0.25, 0 }, &out));
    try t.expectEqualSlices(f64, &.{ 0, 0.5, -0.5 }, &out);
    try t.expectError(error.UnsupportedCorrelation, fitFactor(&.{ 0, 0.7, 0.7, 0.7, 0, 0.1, 0.7, 0.1, 0 }, &out));
}
