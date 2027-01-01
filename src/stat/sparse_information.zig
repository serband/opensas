//! Sparse symmetric information matrix. Store a diagonal and only the
//! lower triangle's structural entries. Eliminating the last effect first
//! leaves a shared intercept until last. Keep fill edges for later passes.
const std = @import("std");
const Entry = @import("design_rows.zig").Entry;
const Sum = @import("reg_fit.zig").Sum;
const List = std.ArrayList(Entry);

pub const Information = struct {
    a: std.mem.Allocator,
    diagonal: []f64,
    lower: []List,
    stored: usize,

    pub fn init(a: std.mem.Allocator, p: usize) !Information {
        const d = try a.alloc(f64, p);
        errdefer a.free(d);
        const lower = try a.alloc(List, p);
        @memset(lower, .empty);
        @memset(d, 0);
        return .{ .a = a, .diagonal = d, .lower = lower, .stored = p };
    }

    pub fn deinit(self: *Information) void {
        for (self.lower) |*list| list.deinit(self.a);
        self.a.free(self.lower);
        self.a.free(self.diagonal);
        self.* = undefined;
    }

    /// Selected inversion changes numbers only. Preserve the factor
    /// without duplicating any lists, fill edges or column indices.
    pub fn saveValues(self: *const Information) ![]f64 {
        const values = try self.a.alloc(f64, self.stored);
        var i = self.diagonal.len;
        @memcpy(values[0..i], self.diagonal);
        for (self.lower) |list| for (list.items) |entry| {
            values[i] = entry.value;
            i += 1;
        };
        std.debug.assert(i == values.len);
        return values;
    }

    pub fn restoreValues(self: *Information, values: []const f64) void {
        var i = self.diagonal.len;
        @memcpy(self.diagonal, values[0..i]);
        for (self.lower) |list| for (list.items) |*entry| {
            entry.value = values[i];
            i += 1;
        };
        std.debug.assert(i == values.len);
    }

    pub fn clear(self: *Information) void {
        @memset(self.diagonal, 0);
        for (self.lower) |list| for (list.items) |*entry| {
            entry.value = 0;
        };
    }

    fn position(items: []const Entry, j: usize) usize {
        var lo: usize = 0;
        var hi = items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (items[mid].column < j) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn add(self: *Information, i: usize, j: usize, value: f64) !void {
        std.debug.assert(j < i);
        const list = &self.lower[i];
        const at = position(list.items, j);
        if (at < list.items.len and list.items[at].column == j) {
            list.items[at].value += value;
        } else {
            // A one-hot design with intercept needs just one edge per level.
            if (list.items.len == list.capacity)
                try list.ensureTotalCapacityPrecise(self.a, @max(1, list.capacity * 2));
            list.insertAssumeCapacity(at, .{ .column = j, .value = value });
            self.stored += 1;
        }
    }

    /// Accumulate X'WX without touching columns absent from this row.
    pub fn update(self: *Information, entries: []const Entry, w: f64, skip: []const bool) !void {
        for (entries, 0..) |x, i| {
            if (skip[x.column]) continue;
            self.diagonal[x.column] += w * x.value * x.value;
            for (entries[0..i]) |y| {
                if (!skip[y.column]) try self.add(x.column, y.column, w * x.value * y.value);
            }
        }
    }

    /// A = L' D L, with unit lower triangular L. Each eliminated column
    /// creates a clique on its remaining neighbours. Reserve even zero
    /// fill edges so selected inversion has all the entries it needs.
    pub fn factor(self: *Information, scratch: []f64) !void {
        const d = self.diagonal;
        @memcpy(scratch, d);
        var i = d.len;
        while (i > 0) {
            i -= 1;
            if (!std.math.isFinite(d[i])) return error.Overflow;
            if (!(d[i] > 1e-12 * scratch[i])) return error.Singular;
            const edges = self.lower[i].items;
            for (edges, 0..) |e, k| {
                const m = e.value / d[i];
                d[e.column] -= m * e.value;
                for (edges[0..k]) |other| try self.add(e.column, other.column, -m * other.value);
            }
            for (edges) |*e| e.value /= d[i];
        }
    }

    pub fn solveTranspose(self: *const Information, b: []f64) void {
        var i = b.len;
        while (i > 0) {
            i -= 1;
            for (self.lower[i].items) |e| b[e.column] -= e.value * b[i];
        }
    }

    pub fn solve(self: *const Information, b: []f64) !void {
        self.solveTranspose(b);
        for (b, self.diagonal) |*v, d| v.* /= d;
        try self.solveLower(b);
    }

    pub fn solveLower(self: *const Information, b: []f64) !void {
        for (self.lower, b) |list, *v| {
            for (list.items) |e| v.* -= e.value * b[e.column];
            if (!std.math.isFinite(v.*)) return error.Overflow;
        }
    }

    fn selected(self: *const Information, i: usize, j: usize) f64 {
        if (i == j) return self.diagonal[i];
        const edges = self.lower[@max(i, j)].items;
        const at = position(edges, @min(i, j));
        std.debug.assert(at < edges.len and edges[at].column == @min(i, j));
        return edges[at].value;
    }

    /// Replace the factor by just those entries of its inverse on the
    /// filled pattern. The diagonal gives variances at unit dispersion.
    pub fn invertSelected(self: *Information, scratch: []f64) !void {
        for (self.lower, self.diagonal) |list, *d| {
            var variance: Sum = .{};
            variance.add(1 / d.*);
            for (list.items, 0..) |x, k| {
                var sum: Sum = .{};
                for (list.items) |y| sum.add(y.value * self.selected(x.column, y.column));
                scratch[k] = -sum.total();
                variance.add(-x.value * scratch[k]);
            }
            for (list.items, 0..) |*x, k| x.value = scratch[k];
            d.* = variance.total();
            if (!(d.* > 0) or !std.math.isFinite(d.*)) return error.Overflow;
        }
    }
};

test "streamed sparse factor fill and inverse match a dense solve across replays" {
    const t = std.testing;
    const dense = @import("genmod_fit.zig");
    var info = try Information.init(t.allocator, 6);
    defer info.deinit();
    var scratch: [6]f64 = undefined;
    for ([_]f64{ 3, 4 }) |diagonal| {
        info.clear();
        var matrix = [_]f64{0} ** 36;
        for (0..6) |i| {
            const j = (i + 1) % 6;
            matrix[i * 6 + i] = diagonal;
            matrix[i * 6 + j] = -1;
            matrix[j * 6 + i] = -1;
            info.diagonal[i] = diagonal;
            try info.add(@max(i, j), @min(i, j), -1);
        }
        try t.expect(dense.cholesky(&matrix, 6));
        try info.factor(&scratch);
        try t.expectEqual(15, info.stored);
        var want: [6]f64 = undefined;
        for (0..6) |column| {
            var x = [_]f64{0} ** 6;
            x[column] = 1;
            var y = x;
            dense.choleskySolve(&matrix, 6, &x);
            try info.solve(&y);
            for (x, y) |a, b| try t.expectApproxEqAbs(a, b, 1e-13);
            want[column] = x[column];
        }
        try info.invertSelected(&scratch);
        for (want, info.diagonal) |a, b| try t.expectApproxEqAbs(a, b, 1e-13);
    }
}
