//! HC0 and independent-working-correlation cluster sandwiches. Project
//! the requested contrasts first, then aggregate only k scores per row.
//! A high-cardinality subject key uses the engine's external sort.
const std = @import("std");
const design = @import("design_reader.zig");
const Sum = @import("reg_fit.zig").Sum;
const agg = @import("../engine/aggregate.zig");
const ct = @import("../engine/column_table.zig");

const Score = struct {
    sum: Sum = .{},
    pub const fields = 1;

    pub fn updatePacked(self: *Score, bytes: []const u8) !void {
        self.sum.add(ct.readF64(bytes));
    }
};

const Scores = struct {
    rows: *design.Reader,
    fit: *const design.Fit,
    directions: []const f64,
    values: []f64,
    slot: usize,

    pub fn rewind(self: *Scores) void {
        self.rows.rewind();
    }

    pub fn finishIfExhausted(self: *Scores) !bool {
        return self.rows.input.rows.finishIfExhausted();
    }

    fn project(self: *Scores, row: design.SparseRow) !void {
        const a = try self.fit.family.weighted(row.weight);
        const point = try a.family.evaluate(row.y, row.trials, row.linearPredictor(self.fit.beta));
        const p = self.rows.width;
        for (self.values, 0..) |*v, j| {
            v.* = a.weight * point.score * row.dot(self.directions[j * p ..][0..p]);
            if (!std.math.isFinite(v.*)) return error.Overflow;
        }
    }

    pub fn nextRawInto(self: *Scores, dst: []u8) !bool {
        const row = try self.rows.nextSparse() orelse return false;
        const width = dst.len - 8 * self.values.len;
        switch (self.rows.input.cells[self.slot]) {
            .num => |x| {
                if (!std.math.isFinite(x)) return error.InvalidSubject;
                ct.writeF64(dst, if (x == 0) 0 else x);
            },
            .str => |s| {
                const id = std.mem.trimEnd(u8, s, " ");
                if (id.len == 0 or id.len > width) return error.InvalidSubject;
                ct.writeCharPadded(dst[0..width], id);
            },
        }
        try self.project(row);
        for (self.values, 0..) |v, i| {
            const score = row.frequency * v;
            if (!std.math.isFinite(score)) return error.Overflow;
            ct.writeF64(dst[width + 8 * i ..], score);
        }
        return true;
    }
};

const Sandwich = struct {
    sums: []Sum,
    values: []f64,

    fn add(self: *Sandwich, frequency: f64) void {
        for (self.values, 0..) |x, i| {
            for (self.values[0 .. i + 1], 0..) |y, j|
                self.sums[i * self.values.len + j].add(frequency * x * y);
        }
    }

    pub fn emit(self: *Sandwich, _: []const u8, state: []const Score) !void {
        for (self.values, state) |*v, item| v.* = item.sum.total();
        self.add(1);
    }
};

/// C is k by p, out is k by k, both row major. With no subject, FREQ
/// represents independent copies. A subject combines all its copies
/// before taking the outer product. WEIGHT always scales the score.
/// No model dispersion multiplier or small sample adjustment is applied.
pub fn covariance(rows: *design.Reader, fit: *const design.Fit, io: std.Io, subject: ?usize, c: []const f64, out: []f64) !agg.Metrics {
    const p = rows.width;
    if (rows.id != fit.design_id or rows.projection != null or p != fit.beta.len or p == 0 or c.len == 0 or c.len % p != 0)
        return error.SchemaMismatch;
    if (fit.alpha_se != null or fit.firth_penalty != null) return error.UnsupportedCovariance;
    const factor = &(fit.factor orelse return error.CovarianceUnavailable);
    const k = c.len / p;
    if (out.len != try std.math.mul(usize, k, k)) return error.SchemaMismatch;
    const a = rows.budget.allocator();
    const directions = try a.dupe(f64, c);
    defer a.free(directions);
    for (0..k) |j| _ = try factor.project(directions[j * p ..][0..p], true);
    const values = try a.alloc(f64, k);
    defer a.free(values);
    const sums = try a.alloc(Sum, out.len);
    defer a.free(sums);
    @memset(sums, .{});
    var scores = Scores{ .rows = rows, .fit = fit, .directions = directions, .values = values, .slot = subject orelse 0 };
    var sink = Sandwich{ .sums = sums, .values = values };
    rows.rewind();
    defer rows.rewind();
    var stats = agg.Metrics{};
    if (subject) |slot| {
        const columns = rows.input.rows.scan.batch.projection.schema;
        if (slot >= columns.len) return error.InvalidColumn;
        const schema = try a.alloc(ct.ColSpec, k + 1);
        defer a.free(schema);
        schema[0] = columns[slot];
        @memset(schema[1..], ct.ColSpec.num("score"));
        stats = try agg.reduceWith(Score, rows.budget, io, schema, &.{.{ .col = 0 }}, fit.rows, &scores, &sink);
        if (stats.groups < 2) return error.TooFewSubjects;
    } else {
        while (try rows.nextSparse()) |row| {
            try scores.project(row);
            sink.add(row.frequency);
            stats.selected += 1;
        }
    }
    if (stats.selected != fit.rows) return error.IncompleteRead;
    for (sums) |s| if (!std.math.isFinite(s.total())) return error.Overflow;
    for (out, 0..) |*v, pos| {
        const i = pos / k;
        const j = pos % k;
        v.* = sums[@max(i, j) * k + @min(i, j)].total();
    }
    return stats;
}
