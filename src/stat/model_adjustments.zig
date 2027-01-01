//! Simultaneous two-sided comparisons of estimated marginal means.
//! The family borrows the margins and settings. It keeps one critical
//! value, never a table of all pairwise tests or training observations.
const std = @import("std");
const reg = @import("reg_fit.zig");
const margins = @import("model_margins.zig");
const Contrast = @import("model_inference.zig").Contrast;
const sim = @import("model_simulation.zig");
const maximum = @import("model_maximum.zig");

pub const Method = enum { none, bon, sidak, scheffe, tukey, dunnett, smm, simulate };
pub const Options = struct { method: Method, control: ?usize = null, samples: usize = 10000, seed: u64 = 94 };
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

pub const Family = struct {
    table: *margins.Margins,
    levels: Levels,
    options: Options,
    count: usize = 0,
    rank: usize = 0,
    participating: usize = 0,
    critical: f64 = 0,
    loadings: []f64 = &.{},
    maxima: []f64 = &.{},

    pub fn init(table: *margins.Margins, levels: Levels, opts: Options) !Family {
        if (levels.len < 2) return error.EmptyHypothesis;
        if (opts.control) |c| {
            if (c >= levels.len or opts.method == .tukey) return error.InvalidControl;
        } else if (opts.method == .dunnett) return error.InvalidControl;
        const a = table.inf.fit.a;
        var family = Family{ .table = table, .levels = levels, .options = opts };
        errdefer family.deinit();
        if (opts.method == .simulate and levels.len > 2) {
            if (@as(f64, @floatFromInt(opts.samples)) * table.alpha < 1) return error.InsufficientSamples;
            family.maxima = try a.alloc(f64, opts.samples);
            @memset(family.maxima, 0);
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
                if (opts.method == .scheffe) try basis.add(a, table.work);
                if (family.maxima.len > 0)
                    try sim.update(family.maxima, opts.seed, table.inf.tests.df, &table.inf.fit.factor.?, table.work);
            }
        }
        if (family.count == 0) return error.EmptyHypothesis;
        family.rank = basis.rank;
        family.participating = std.mem.countScalar(bool, member, true);
        if (opts.method == .tukey and (try std.math.mul(usize, family.participating, family.participating - 1)) / 2 != family.count)
            return error.IncompleteFamily;
        if (opts.method == .dunnett and family.count > 1) family.loadings = try family.controlLoadings(member);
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
        self.table.inf.fit.a.free(self.maxima);
        self.table.inf.fit.a.free(self.loadings);
        self.* = undefined;
    }

    pub fn difference(self: *const Family, i: usize, j: usize) !Result {
        if (i >= self.levels.len or j >= self.levels.len or i == j) return error.InvalidComparison;
        if (self.options.control) |c| if (i != c and j != c) return error.InvalidControl;
        const raw = try self.table.difference(self.levels[i], self.levels[j]);
        const radius = raw.se * self.critical;
        if (!std.math.isFinite(raw.estimate + radius) or !std.math.isFinite(raw.estimate - radius)) return error.Overflow;
        return .{ .raw = raw, .adjusted_p = if (raw.p_value) |p| try self.probability(@abs(raw.statistic.?), p) else null, .lower = raw.estimate - radius, .upper = raw.estimate + radius };
    }

    fn distribution(self: *const Family) maximum.Distribution {
        return switch (self.options.method) {
            .smm => .{ .smm = self.count },
            .tukey => .{ .tukey = self.participating },
            .dunnett => .{ .dunnett = self.loadings },
            else => unreachable,
        };
    }

    fn probability(self: *const Family, t: f64, raw: f64) !f64 {
        if (self.count == 1 or self.options.method == .none) return raw;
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

    fn quantile(self: *const Family) !f64 {
        const original = self.table.inf.tests.critical;
        if (self.count == 1 or self.options.method == .none) return original;
        const m: f64 = @floatFromInt(self.count);
        const df = self.table.inf.tests.df;
        const alpha = self.table.alpha;
        switch (self.options.method) {
            .simulate => return @max(original, sim.critical(self.maxima, alpha)),
            .bon, .sidak => {
                const tail = if (self.options.method == .bon) alpha / m else -std.math.expm1(std.math.log1p(-alpha) / m);
                return (try self.table.inf.fit.coefficientTests(tail)).critical;
            },
            .scheffe => if (df) |d| return @import("glm_scheffe.zig").critical(d, alpha, self.rank),
            else => {},
        }
        var lo = original;
        var hi = lo * 2;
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

    // For a shared control, recover Corr(Di,Dj) = li*lj from the
    // three pair variances. Verify every pair, including for adjusted
    // means, before using one-factor integration.
    fn controlLoadings(self: *const Family, member: []const bool) ![]f64 {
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
        const first = try self.correlation(ids, se, 0, 1);
        if (n == 2) {
            @memset(out, @sqrt(@abs(first)));
        } else {
            const second = try self.correlation(ids, se, 0, 2);
            const third = try self.correlation(ids, se, 1, 2);
            if (first == 0 or second == 0 or third == 0) return error.UnsupportedCorrelation;
            out[0] = @sqrt(first * second / third);
            for (1..n) |i| out[i] = (try self.correlation(ids, se, 0, i)) / out[0];
            for (1..n) |i| {
                for (i + 1..n) |j| {
                    const corr = try self.correlation(ids, se, i, j);
                    if (@abs(corr - out[i] * out[j]) > 1e-8) return error.UnsupportedCorrelation;
                }
            }
        }
        for (out) |v| if (!(@abs(v) < 1)) return error.UnsupportedCorrelation;
        return out;
    }

    fn correlation(self: *const Family, ids: []const usize, se: []const f64, i: usize, j: usize) !f64 {
        const d = try self.table.difference(self.levels[ids[i]], self.levels[ids[j]]);
        return (se[i] * se[i] + se[j] * se[j] - d.se * d.se) / (2 * se[i] * se[j]);
    }
};
