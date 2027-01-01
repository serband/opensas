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

fn averages(a: std.mem.Allocator, reader: *rows.Reader, at: ?[]const Setting, include_missing: bool) ![]f64 {
    const plan = reader.plan;
    const n = plan.numeric.len + plan.classes.len + plan.interactions.len;
    if (at) |list| try validate(plan, list);
    const out = try a.alloc(f64, n);
    errdefer a.free(out);
    var slots = plan.numeric.len;
    for (plan.interactions) |t| slots += t.numeric.len;
    const at_mode = at != null;
    const acc = try a.alloc(Sum, if (at_mode) slots else n);
    defer a.free(acc);
    for (acc) |*s| s.* = .{};
    var den: Sum = .{};
    reader.rewind();
    defer reader.rewind();
    while (try reader.nextPopulation(include_missing)) |row| {
        const cells = row.cells;
        const w = row.frequency.num * (if (at_mode) row.weight.num else 1);
        if (!std.math.isFinite(w)) return error.InvalidObservation;
        den.add(w);
        var k: usize = 0;
        for (plan.numeric) |slot| {
            acc[k].add(cells[slot].num * w);
            k += 1;
        }
        if (at_mode) {
            for (plan.interactions) |term| for (term.numeric) |slot| {
                acc[k].add(cells[slot].num * w);
                k += 1;
            };
        } else {
            for (plan.classes) |_| {
                acc[k].add(w);
                k += 1;
            }
            for (plan.interactions) |term| {
                var product: f64 = 1;
                for (term.numeric) |slot| product *= cells[slot].num;
                acc[k].add(product * w);
                k += 1;
            }
        }
    }
    const total = den.total();
    if (total == 0) return error.NoObservations;
    if (!std.math.isFinite(total)) return error.Overflow;
    if (at_mode) {
        var k: usize = 0;
        for (plan.numeric) |slot| {
            out[k] = atValue(at, slot) orelse acc[k].total() / total;
            k += 1;
        }
        var oi = plan.numeric.len;
        for (plan.classes) |_| {
            out[oi] = 1;
            oi += 1;
        }
        var base = plan.numeric.len;
        for (plan.interactions) |term| {
            var product: f64 = 1;
            for (term.numeric, 0..) |slot, j| product *= atValue(at, slot) orelse (acc[base + j].total() / total);
            base += term.numeric.len;
            out[oi] = product;
            oi += 1;
        }
    } else {
        for (out, acc) |*o, *s| o.* = s.total() / total;
    }
    for (out) |v| if (!std.math.isFinite(v)) return error.Overflow;
    return out;
}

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

    /// A stored model has no training rows. Supply all numeric values.
    pub fn stored(model: *Model, at: []const Setting, alpha: f64) !Margins {
        return fromSettings(model.encoding, &model.fit, at, alpha);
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
