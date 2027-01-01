//! Equal-cell and empirical marginal means over a replayable design.
//! Construct contrasts without expanding a grid of observations.
const std = @import("std");
const rows = @import("design_rows.zig");
const Sum = @import("reg_fit.zig").Sum;
pub const Setting = struct { column: usize, value: f64 };

const empirical = @import("model_population.zig");
pub const Options = struct {
    at: ?[]const Setting = null,
    singular: f64 = 1e-4,
    weighting: enum { equal, observed, bylevel } = .equal,
    // In SAS the default numeric products use the fit sample. AT
    // means and observed proportions also include unused responses.
    population: enum { automatic, estimation, predictors } = .automatic,

    fn includeMissing(self: Options, observed: bool) bool {
        return switch (self.population) {
            .automatic => observed or self.at != null,
            .estimation => false,
            .predictors => true,
        };
    }
};

fn used(plan: rows.Plan, col: usize) bool {
    for (plan.numeric) |s| if (s == col) return true;
    for (plan.interactions) |t| for (t.numeric) |s| if (s == col) return true;
    return false;
}

fn validate(plan: rows.Plan, at: []const Setting) !void {
    for (at, 0..) |s, i| {
        if (!std.math.isFinite(s.value) or !used(plan, s.column)) return error.InvalidSetting;
        for (at[0..i]) |p| if (p.column == s.column) return error.InvalidSetting;
    }
}

fn atValue(at: ?[]const Setting, col: usize) ?f64 {
    if (at) |xs| for (xs) |s| if (s.column == col) return s.value;
    return null;
}

fn factorCount(plan: rows.Plan) usize {
    var n = plan.numeric.len;
    for (plan.interactions) |term| n += term.numeric.len;
    return n;
}

// Without AT we need E[product] over estimation rows. AT uses the
// individual means, including rows whose response alone is missing.
// Keep factor occurrences in term order so x*x and x*z can be evaluated
// at a partial set of supplied values without retaining observations.
const Moments = struct {
    acc: []Sum,
    den: Sum = .{},
    at: bool,

    fn init(a: std.mem.Allocator, plan: rows.Plan, at: bool) !Moments {
        const acc = try a.alloc(Sum, if (at) factorCount(plan) else terms.count(plan));
        @memset(acc, .{});
        return .{ .acc = acc, .at = at };
    }

    fn add(self: *Moments, plan: rows.Plan, row: @import("data_selection.zig").Observation) !void {
        const w = row.frequency.num * (if (self.at) row.weight.num else 1);
        if (!std.math.isFinite(w)) return error.InvalidObservation;
        self.den.add(w);
        var k: usize = 0;
        for (plan.numeric) |slot| {
            self.acc[k].add(row.cells[slot].num * w);
            k += 1;
        }
        if (self.at) {
            for (plan.interactions) |term| for (term.numeric) |slot| {
                self.acc[k].add(row.cells[slot].num * w);
                k += 1;
            };
        } else {
            for (plan.classes) |_| {
                self.acc[k].add(w);
                k += 1;
            }
            for (plan.interactions) |term| {
                var product: f64 = 1;
                for (term.numeric) |slot| product *= row.cells[slot].num;
                self.acc[k].add(product * w);
                k += 1;
            }
        }
    }

    fn finish(self: Moments, a: std.mem.Allocator) ![]f64 {
        const total = self.den.total();
        if (total == 0) return error.NoObservations;
        if (!std.math.isFinite(total)) return error.Overflow;
        const out = try a.alloc(f64, self.acc.len);
        errdefer a.free(out);
        for (out, self.acc) |*v, s| {
            v.* = s.total() / total;
            if (!std.math.isFinite(v.*)) return error.Overflow;
        }
        return out;
    }
};

fn evaluateAt(a: std.mem.Allocator, plan: rows.Plan, means: []const f64, at: []const Setting) ![]f64 {
    try validate(plan, at);
    const out = try a.alloc(f64, terms.count(plan));
    errdefer a.free(out);
    for (plan.numeric, 0..) |slot, i| out[i] = atValue(at, slot) orelse means[i];
    var k = plan.numeric.len;
    const start = k + plan.classes.len;
    @memset(out[k..start], 1);
    for (plan.interactions, out[start..]) |term, *v| {
        v.* = 1;
        for (term.numeric) |slot| {
            v.* *= atValue(at, slot) orelse means[k];
            k += 1;
        }
        if (!std.math.isFinite(v.*)) return error.Overflow;
    }
    return out;
}

fn averages(a: std.mem.Allocator, reader: *rows.Reader, at: ?[]const Setting, include_missing: bool) ![]f64 {
    if (at) |list| try validate(reader.plan, list);
    var moments = try Moments.init(a, reader.plan, at != null);
    defer a.free(moments.acc);
    reader.rewind();
    defer reader.rewind();
    while (try reader.nextPopulation(include_missing)) |row| try moments.add(reader.plan, row);
    const means = try moments.finish(a);
    const list = at orelse return means;
    defer a.free(means);
    return evaluateAt(a, reader.plan, means, list);
}

pub const Summary = struct {
    products: []const f64,
    factors: []const f64,

    /// One extra replay, including for a model selected from a larger cohort.
    pub fn capture(arena: std.mem.Allocator, reader: *rows.Reader) !?Summary {
        const plan = reader.plan;
        if (factorCount(plan) == 0) return null;
        const a = reader.budget.allocator();
        var products = try Moments.init(a, plan, false);
        defer a.free(products.acc);
        var factors = try Moments.init(a, plan, true);
        defer a.free(factors.acc);
        reader.rewind();
        defer reader.rewind();
        while (try reader.nextPopulation(true)) |row| {
            try factors.add(plan, row);
            if (row.isMissing(plan.response)) continue;
            if (plan.trials) |slot| if (row.isMissing(slot)) continue;
            try products.add(plan, row);
        }
        return .{ .products = try products.finish(arena), .factors = try factors.finish(arena) };
    }

    pub fn write(self: Summary, out: *@import("model_store.zig").Output) !void {
        for ([_][]const f64{ self.products, self.factors }) |values| {
            try out.count(values.len);
            for (values) |v| try out.number(v);
        }
    }

    fn readValues(input: *@import("model_store.zig").Input, arena: std.mem.Allocator, n: usize) ![]const f64 {
        if (try input.length(8) != n) return error.CorruptStore;
        const vals = try arena.alloc(f64, n);
        for (vals) |*v| v.* = try input.number();
        return vals;
    }

    pub fn read(input: *@import("model_store.zig").Input, arena: std.mem.Allocator, plan: rows.Plan) !Summary {
        const products = try readValues(input, arena, terms.count(plan));
        const factors = try readValues(input, arena, factorCount(plan));
        if (factors.len == 0) return error.CorruptStore;
        return .{ .products = products, .factors = factors };
    }
};

const terms = @import("model_terms.zig");
const inference = @import("model_inference.zig");
const Model = @import("fitted_model.zig").Model;
const design = @import("design_reader.zig");
pub const Level = struct { column: usize, rank: usize };

fn fixedFor(fixed: []const Level, c: rows.Effect) ?usize {
    for (fixed) |f| if (f.column == c.store.options.column) return f.rank;
    return null;
}

pub const Margins = struct {
    encoder: rows.Encoder,
    inf: design.Inference,
    alpha: f64,
    values: []f64,
    work: []f64,
    ranks: []usize,
    population: ?empirical.Population = null,

    /// Null uses the FREQ-weighted mean of each covariate product.
    /// AT (including an empty list) uses products of weighted means
    /// for factors without an explicit setting.
    pub fn init(reader: *design.Reader, fit: *const design.Fit, at: ?[]const Setting, alpha: f64) !Margins {
        return initWithOptions(reader, fit, .{ .at = at }, alpha);
    }

    /// Observed margins borrow the reader for subsequent coefficient
    /// requests. BYLEVEL overrides AT, as in PROC MIXED and GLIMMIX.
    pub fn initWithOptions(reader: *design.Reader, fit: *const design.Fit, options: Options, alpha: f64) !Margins {
        if (reader.id != fit.design_id or reader.width != fit.beta.len or reader.projection != null) return error.SchemaMismatch;
        if (!(options.singular > 0 and options.singular < 1)) return error.InvalidTolerance;
        const bylevel = options.weighting == .bylevel;
        // BYLEVEL obtains every moment from the requested subgroup.
        const values = if (bylevel) blk: {
            const slots = try fit.a.alloc(f64, terms.count(reader.plan));
            @memset(slots, 1);
            break :blk slots;
        } else try averages(fit.a, reader, options.at, options.includeMissing(false));
        errdefer fit.a.free(values);
        var table = try open(reader.encoder(), fit, values, alpha);
        if (options.weighting != .equal) table.population = .{
            .reader = reader,
            .bylevel = bylevel,
            .include_missing = options.includeMissing(true),
            .singular = options.singular,
        };
        return table;
    }

    /// Null uses the default product means. An empty list requests AT
    /// MEANS. Older stores still accept complete explicit settings.
    pub fn stored(model: *Model, at: ?[]const Setting, alpha: f64) !Margins {
        const summary = model.summary orelse return fromSettings(model.encoding, &model.fit, at orelse &.{}, alpha);
        const a = model.fit.a;
        const values = if (at) |list| try evaluateAt(a, model.encoding.plan, summary.factors, list) else try a.dupe(f64, summary.products);
        errdefer a.free(values);
        return open(model.encoding, &model.fit, values, alpha);
    }

    pub fn fromSettings(enc: rows.Encoder, fit: *const design.Fit, at: []const Setting, alpha: f64) !Margins {
        const plan = enc.plan;
        try validate(plan, at);
        const values = try fit.a.alloc(f64, terms.count(plan));
        errdefer fit.a.free(values);
        for (values, 0..) |*value, i| {
            value.* = 1;
            const term = terms.get(plan, enc.blocks, i);
            for (term.numeric) |slot| value.* *= atValue(at, slot) orelse return error.MissingSetting;
            if (!std.math.isFinite(value.*)) return error.Overflow;
        }
        return open(enc, fit, values, alpha);
    }

    fn open(enc: rows.Encoder, fit: *const design.Fit, values: []f64, alpha: f64) !Margins {
        var inf = try fit.inference(alpha);
        errdefer inf.deinit();
        const work = try fit.a.alloc(f64, fit.beta.len);
        errdefer fit.a.free(work);
        var max: usize = 1;
        for (enc.plan.interactions) |term| max = @max(max, term.classes.len);
        return .{ .encoder = enc, .inf = inf, .alpha = alpha, .values = values, .work = work, .ranks = try fit.a.alloc(usize, max) };
    }

    pub fn deinit(self: *Margins) void {
        const a = self.inf.fit.a;
        a.free(self.values);
        a.free(self.work);
        a.free(self.ranks);
        self.inf.deinit();
        self.* = undefined;
    }

    /// Return the linear coefficients L under the chosen population.
    pub fn coefficients(self: *Margins, fixed: []const Level, out: []f64) !void {
        return self.build(fixed, null, out);
    }

    pub fn validateLevels(self: *Margins, fixed: []const Level) !void {
        const enc = self.encoder;
        for (fixed, 0..) |level, i| {
            for (fixed[0..i]) |other| if (other.column == level.column) return error.InvalidSetting;
            var known: ?*@import("class_store.zig").Store = null;
            for (0..self.values.len) |j| {
                const term = terms.get(enc.plan, enc.blocks, j);
                for (term.classes) |c| {
                    if (c.store.options.column != level.column) continue;
                    if (known != null and known != c.store) return error.SchemaMismatch;
                    known = c.store;
                    if (level.rank >= c.store.count) return error.InvalidRank;
                }
            }
            if (known == null) return error.InvalidSetting;
        }
    }

    const Slice = struct {
        count: usize = 1,
        weight: f64,

        fn init(term: terms.Term, product: f64, fixed: []const Level) !Slice {
            var part = Slice{ .weight = product };
            if (product == 0) return .{ .count = 0, .weight = 0 };
            for (term.classes) |c| {
                if (fixedFor(fixed, c)) |rank| {
                    if (c.reference == rank) return .{ .count = 0, .weight = 0 };
                } else {
                    if (c.store.count == 0) return error.EmptyHypothesis;
                    part.count = try std.math.mul(usize, part.count, c.width());
                    part.weight /= @floatFromInt(c.store.count);
                }
            }
            return part;
        }

        fn matches(term: terms.Term, ranks: []const usize, fixed: []const Level) bool {
            for (term.classes, ranks) |c, rank| {
                if (fixedFor(fixed, c)) |want| if (rank != want) return false;
            }
            return true;
        }
    };

    // A missing column is harmless only when its net coefficient is
    // zero. Count the two sets and their intersection analytically.
    // No need to materialize cells that the engine never observed.
    fn build(self: *Margins, left: []const Level, right: ?[]const Level, out: []f64) !void {
        const enc = self.encoder;
        if (out.len != self.inf.fit.beta.len) return error.SchemaMismatch;
        try self.validateLevels(left);
        if (right) |list| try self.validateLevels(list);
        if (self.population) |pop| {
            try pop.coefficients(self, left, out);
            if (right) |list| {
                const a = self.inf.fit.a;
                const other = try a.alloc(f64, out.len);
                defer a.free(other);
                try pop.coefficients(self, list, other);
                for (out, other) |*x, y| x.* -= y;
            }
            return;
        }
        @memset(out, 0);
        if (enc.plan.intercept and right == null) out[0] = 1;
        for (self.values, 0..) |product, i| {
            const term = terms.get(enc.plan, enc.blocks, i);
            const x = try Slice.init(term, product, left);
            const y = if (right) |list| try Slice.init(term, product, list) else Slice{ .count = 0, .weight = 0 };
            var common: usize = 0;
            if (x.count != 0 and y.count != 0 and x.weight == y.weight) {
                common = 1;
                for (term.classes) |c| {
                    const l = fixedFor(left, c);
                    const r = fixedFor(right.?, c);
                    if (l != null and r != null and l != r) {
                        common = 0;
                        break;
                    }
                    if (l == null and r == null) common = try std.math.mul(usize, common, c.width());
                }
            }
            var needed = try std.math.add(usize, x.count - common, y.count - common);
            if (needed == 0) continue;
            const ranks = self.ranks[0..term.classes.len];
            for (0..term.width) |off| {
                try terms.ranks(enc.plan, enc.blocks, i, off, ranks);
                const a = if (x.count > 0 and Slice.matches(term, ranks, left)) x.weight else 0;
                const b = if (y.count > 0 and Slice.matches(term, ranks, right.?)) y.weight else 0;
                if (a == b) continue;
                out[term.start + off] = a - b;
                // With unequal weights a shared column satisfies one
                // requirement from each side of the difference.
                const covered: usize = if (a != 0 and b != 0) 2 else 1;
                if (covered > needed) return error.SchemaMismatch;
                needed -= covered;
            }
            if (needed != 0) return error.NonEstimable;
        }
    }

    pub fn mean(self: *Margins, fixed: []const Level) !inference.Prediction {
        const l = self.work[0..self.inf.fit.beta.len];
        try self.coefficients(fixed, l);
        var result = try self.inf.predict(l);
        result.individual = null;
        return result;
    }

    pub fn differenceCoefficients(self: *Margins, left: []const Level, right: []const Level, out: []f64) !void {
        return self.build(left, right, out);
    }

    /// Differences are on the linear predictor scale. Test the difference
    /// directly, as the individual means can each be non-estimable.
    pub fn difference(self: *Margins, left: []const Level, right: []const Level) !inference.Contrast {
        const l = self.work;
        try self.differenceCoefficients(left, right, l);
        return self.inf.contrast(l);
    }
};
