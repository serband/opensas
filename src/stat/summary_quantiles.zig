//! Exact empirical percentiles for MEANS. A sorted source supplies one
//! positive mass per value. A boundary averages the surrounding values.
const std = @import("std");
const proc = @import("../proc.zig");
const Value = @import("../value.zig").Value;
const percents = [_]u8{ 1, 5, 10, 20, 25, 30, 40, 50, 60, 70, 75, 80, 90, 95, 99 };
const fields = [_][]const u8{ "p1", "p5", "p10", "p20", "q1", "p30", "p40", "median", "p60", "p70", "q3", "p80", "p90", "p95", "p99" };

pub fn needed(stats: []const proc.StatKind) bool {
    for (stats) |kind| switch (kind) {
        .p1, .p5, .p10, .p20, .q1, .p30, .p40, .median, .p60, .p70, .q3, .p80, .p90, .p95, .p99, .qrange => return true,
        else => {},
    };
    return false;
}

pub const Ranks = struct {
    total: f64,
    cumulative: f64 = 0,
    last: f64 = Value.missing.num,
    index: usize = 0,
    values: [percents.len]f64 = undefined,

    pub fn accept(self: *Ranks, x: f64, mass: f64) void {
        if (!(mass > 0)) return;
        const end = self.cumulative + mass;
        const tol = @min(500 * std.math.floatEps(f64) * self.total, 1e-6);
        while (self.index < percents.len) : (self.index += 1) {
            const target = self.total * (@as(f64, @floatFromInt(percents[self.index])) / 100);
            // Defer an exact boundary until the next positive value arrives.
            if (target >= end - tol) break;
            self.values[self.index] = if (@abs(target - self.cumulative) <= tol) proc.univMidpoint(self.last, x) else x;
        }
        self.cumulative = end;
        self.last = x;
    }

    pub fn finish(self: *Ranks, stats: *proc.Stats) void {
        @memset(self.values[self.index..], self.last);
        inline for (fields, self.values) |name, x| @field(stats, name) = x;
    }
};

const Pair = struct {
    x: f64,
    w: f64,
    fn less(_: void, a: Pair, b: Pair) bool {
        return a.x < b.x;
    }
};

/// Resident MEANS uses the same rule as the external sorted run.
pub fn weighted(a: std.mem.Allocator, rows: []const []const Value, ci: usize, wc: usize, s: *proc.Stats) !void {
    const pairs = try a.alloc(Pair, rows.len);
    defer a.free(pairs);
    var n: usize = 0;
    for (rows) |row| {
        const x = row[ci].num;
        const w = row[wc].num;
        if (std.math.isNan(x) or !(w > 0)) continue;
        pairs[n] = .{ .x = x, .w = w };
        n += 1;
    }
    std.mem.sort(Pair, pairs[0..n], {}, Pair.less);
    var ranks = Ranks{ .total = s.sumw };
    for (pairs[0..n]) |p| ranks.accept(p.x, p.w);
    ranks.finish(s);
}

test "Summary weighted percentiles average at a fractional boundary and skip zero mass" {
    var q = Ranks{ .total = 0.1 + 0.2 + 0.3 };
    q.accept(2, 0.1);
    q.accept(5, 0.2);
    q.accept(6, 0);
    q.accept(9, 0.3);
    try std.testing.expectEqual(@as(f64, 5), q.values[4]);
    try std.testing.expectEqual(@as(f64, 7), q.values[7]);
    try std.testing.expectEqual(@as(f64, 9), q.values[10]);
}
