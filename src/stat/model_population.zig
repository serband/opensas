//! Observed CLASS margins and within-level covariate moments.
//! One pass per requested setting. Storage depends on coefficient
//! and term counts, including when the source lives in WORK.
const std = @import("std");
const margins = @import("model_margins.zig");
const rows = @import("design_rows.zig");
const terms = @import("model_terms.zig");
const Observation = @import("data_selection.zig").Observation;
const Sum = @import("reg_fit.zig").Sum;

fn matches(classes: []const rows.Effect, fixed: []const margins.Level, obs: Observation) !bool {
    for (classes) |c| {
        const col = c.store.options.column;
        for (fixed) |f| {
            if (f.column != col) continue;
            if (try c.store.lookup(obs.cells[col]) != f.rank) return false;
        }
    }
    return true;
}

// For an A*B term with A fixed, OM puts overall B proportions on
// the main effect but conditional proportions on the interaction.
// Check the discrepancy in full coding, including omitted references.
// SAS uses the last sorted level for its redundant CLASS columns.
const Cross = struct {
    term: usize,
    axis: usize,
    rank: usize,
    counts: []Count,
    total: Sum = .{},
    matched: Sum = .{},

    const Count = struct { all: Sum = .{}, subset: Sum = .{} };

    fn add(self: *Cross, enc: rows.Encoder, obs: Observation, w: f64) !void {
        const pair = enc.plan.interactions[self.term].classes;
        const selected = pair[self.axis].store;
        const free = pair[1 - self.axis].store;
        const i = try selected.lookup(obs.cells[selected.options.column]) orelse return error.NonEstimable;
        const j = try free.lookup(obs.cells[free.options.column]) orelse return error.NonEstimable;
        self.total.add(w);
        self.counts[j].all.add(w);
        if (i == self.rank) {
            self.matched.add(w);
            self.counts[j].subset.add(w);
        }
    }

    fn finish(self: Cross, enc: rows.Encoder, out: []f64, tolerance: f64) !void {
        const pair = enc.plan.interactions[self.term].classes;
        const block = &enc.blocks[self.term];
        const last = pair[self.axis].store.count - 1;
        const n = self.total.total();
        const m = self.matched.total();
        if (!(n > 0 and m > 0)) return error.NonEstimable;
        var needed: usize = 0;
        for (self.counts, 0..) |count, j| {
            const p = count.all.total() / n;
            const q = count.subset.total() / m;
            if (@abs(p - q) > tolerance) return error.NonEstimable;
            if (pair[1 - self.axis].reference == j) continue;
            if (self.rank != last and pair[self.axis].reference != self.rank and q != 0) needed += 1;
            if (pair[self.axis].reference != last and (if (self.rank == last) p else p - q) != 0) needed += 1;
        }
        // Complete the omitted last row to give the main effect its
        // requested marginal. This also recodes arbitrary references.
        var ranks: [2]usize = undefined;
        for (0..block.width) |offset| {
            try block.ranks(enc.plan.interactions[self.term], offset, &ranks);
            const i = ranks[self.axis];
            const count = self.counts[ranks[1 - self.axis]];
            const p = count.all.total() / n;
            const q = count.subset.total() / m;
            const coefficient = if (i == last) (if (self.rank == last) p else p - q) else if (i == self.rank) q else 0;
            out[block.start + offset] = coefficient;
            if (coefficient != 0) needed -= 1;
        }
        if (needed != 0) return error.NonEstimable;
    }
};

pub const Population = struct {
    reader: *rows.Reader,
    bylevel: bool,
    include_missing: bool,
    singular: f64,

    pub fn coefficients(self: Population, table: *margins.Margins, fixed: []const margins.Level, out: []f64) !void {
        const enc = table.encoder;
        const plan = enc.plan;
        const a = table.inf.fit.a;
        const sums = try a.alloc(Sum, out.len);
        defer a.free(sums);
        const mass = try a.alloc(Sum, table.values.len);
        defer a.free(mass);
        @memset(sums, .{});
        @memset(mass, .{});
        const main = plan.numeric.len + plan.classes.len;
        var crosses: std.ArrayList(Cross) = .empty;
        defer {
            for (crosses.items) |cross| a.free(cross.counts);
            crosses.deinit(a);
        }
        if (!self.bylevel) for (plan.interactions, 0..) |term, k| {
            if (term.classes.len < 2) continue;
            var n: usize = 0;
            var axis: usize = 0;
            var rank: usize = 0;
            for (term.classes, 0..) |c, i| for (fixed) |f| {
                if (f.column != c.store.options.column) continue;
                n += 1;
                axis = i;
                rank = f.rank;
            };
            if (n == 0 or n == term.classes.len) continue;
            if (term.classes.len != 2 or term.numeric.len != 0) return error.UnsupportedInteraction;
            // A conditional interaction needs the corresponding
            // main effects in order to complete the last row.
            for (term.classes) |dim| {
                for (plan.classes) |parent| {
                    if (parent.store == dim.store and parent.reference == dim.reference) break;
                } else return error.UnsupportedInteraction;
            }
            try crosses.ensureUnusedCapacity(a, 1);
            const counts = try a.alloc(Cross.Count, term.classes[1 - axis].store.count);
            @memset(counts, .{});
            crosses.appendAssumeCapacity(.{ .term = k, .axis = axis, .rank = rank, .counts = counts });
        };
        self.reader.rewind();
        defer self.reader.rewind();
        var seen = false;
        scan: while (try self.reader.nextPopulation(self.include_missing)) |obs| {
            // BYLEVEL conditions every term on the entire setting.
            // OM conditions a term only on its own fixed CLASS variables.
            if (self.bylevel) {
                if (!try matches(plan.classes, fixed, obs)) continue;
                for (plan.interactions) |term| {
                    if (!try matches(term.classes, fixed, obs)) continue :scan;
                }
            }
            seen = true;
            const w = obs.frequency.num * obs.weight.num;
            if (!std.math.isFinite(w)) return error.InvalidObservation;
            for (crosses.items) |*cross| try cross.add(enc, obs, w);
            for (table.values, 0..) |v, i| {
                const term = terms.get(plan, enc.blocks, i);
                if (!self.bylevel and !try matches(term.classes, fixed, obs)) continue;
                mass[i].add(w);
                const block = if (i < main) null else &enc.blocks[i - main];
                const offset = enc.classOffset(term.classes, block, obs) catch |err| switch (err) {
                    error.MissingLevel => return error.NonEstimable,
                    else => return err,
                };
                const j = offset orelse continue;
                var product = v;
                if (self.bylevel) {
                    product = 1;
                    for (term.numeric) |slot| product *= obs.cells[slot].num;
                }
                sums[term.start + j].add(w * product);
            }
        }
        if (!seen) return error.NonEstimable;
        if (plan.intercept) out[0] = 1;
        var largest: f64 = 1;
        for (mass, 0..) |m, i| {
            const total = m.total();
            if (!std.math.isFinite(total)) return error.Overflow;
            if (total <= 0) return error.NonEstimable;
            const term = terms.get(plan, enc.blocks, i);
            for (term.start..term.start + term.width) |j| {
                out[j] = sums[j].total() / total;
                if (!std.math.isFinite(out[j])) return error.Overflow;
                largest = @max(largest, @abs(out[j]));
            }
        }
        for (crosses.items) |cross| try cross.finish(enc, out, self.singular * largest);
    }
};
