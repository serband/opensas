//! Gaussian paths on a fixed descending grid of L1 values. Fit one fold
//! at a time, then refit the path on training data. Keep O(width + grid)
//! state, with neither a Gram matrix nor a residual vector per observation.
const std = @import("std");
const design = @import("design_reader.zig");
const partition = @import("model_partition.zig");
const validation = @import("model_validation.zig");
const Sum = @import("reg_fit.zig").Sum;

pub const Options = struct {
    l1: []const f64,
    l2: f64 = 0,
    partition: partition.Plan = .{},
    choose: enum { last, validate, cv } = .last,
    tolerance: f64 = 1e-10,
    max_iterations: usize = 2000,
};

pub const Point = struct {
    l1: f64,
    iterations: usize = 0,
    sse: f64 = 0,
    kkt: f64 = 0,
    validation_loss: ?validation.Loss = null,
    cv_sse: ?f64 = null,
};

pub const Path = struct {
    a: std.mem.Allocator,
    source_id: usize,
    split: partition.Split,
    points: []Point,
    chosen: usize = 0,
    /// Selected coefficients in the original design units.
    beta: []f64,

    pub fn deinit(self: *Path) void {
        self.a.free(self.points);
        self.a.free(self.beta);
        self.* = undefined;
    }

    pub fn assess(self: *const Path, source: *design.Reader, role: partition.Role) !validation.Loss {
        if (source.id != self.source_id or source.mask != null or source.projection != null) return error.SchemaMismatch;
        return validation.score(source, self.split.subset(role), .gaussian_identity, self.beta);
    }
};

const Column = struct {
    mean: f64 = 0,
    mass: f64 = 0,
    css: f64 = 0,
    norm: f64 = 0,

    fn add(self: *Column, x: f64, w: f64) void {
        self.mass += w;
        const d = x - self.mean;
        self.mean += d * (w / self.mass);
        self.css += w * d * (x - self.mean);
    }
};

/// Slot zero holds response moments. Merge implicit zeros in one
/// operation so that centering a sparse design never densifies a row.
fn center(rows: *design.Reader, columns: []Column) !f64 {
    @memset(columns, .{});
    rows.rewind();
    var n: Sum = .{};
    while (try rows.nextSparse()) |row| {
        const w = row.mass();
        if (!(w > 0)) return error.InvalidObservation;
        n.add(row.frequency);
        columns[0].add(row.y, w);
        for (row.entries) |e| if (e.column != 0 and e.value != 0) {
            columns[e.column].add(e.value, w);
        };
    }
    if (columns[0].mass == 0) return error.EmptyPartition;
    if (n.total() <= 1) return error.InsufficientObservations;
    if (!std.math.isFinite(n.total()) or !std.math.isFinite(columns[0].mass)) return error.Overflow;
    for (columns) |*col| {
        const zeros = columns[0].mass - col.mass;
        if (zeros > 0) col.add(0, zeros);
        if (!std.math.isFinite(col.css) or !std.math.isFinite(col.mean) or col.css < 0) return error.Overflow;
        col.norm = @sqrt(col.css);
    }
    return @sqrt(n.total() - 1);
}

fn gradient(rows: *design.Reader, columns: []const Column, beta: []const f64, grad: []Sum) !f64 {
    @memset(grad, .{});
    var sse: Sum = .{};
    rows.rewind();
    while (try rows.nextSparse()) |row| {
        const d = row.dot(beta) - row.y;
        const residual = row.mass() * d;
        sse.add(residual * d);
        for (row.entries) |e| grad[e.column].add(residual * e.value);
    }
    for (columns[1..], grad[1..]) |c, *g| {
        const x = if (c.norm > 0) (g.total() - c.mean * grad[0].total()) / c.norm else 0;
        if (!std.math.isFinite(x)) return error.Overflow;
        g.* = .{};
        g.add(x);
    }
    if (!std.math.isFinite(sse.total())) return error.Overflow;
    return sse.total();
}

fn soft(x: f64, threshold: f64) f64 {
    return std.math.copysign(@max(0, @abs(x) - threshold), x);
}

// In coordinates b_j = beta_j * sqrt(CSS_j), the penalty is
// L1/sqrt(sum(FREQ)-1) * |b|_1 + L2/2 * ||b||^2. The intercept
// follows the weighted means and is never penalized.
const Solver = struct {
    cols: []const Column,
    beta: []f64,
    next: []f64,
    grad: []Sum,
    trial: []Sum,
    sse: f64,
    step: f64 = 1,

    fn solve(self: *Solver, rows: *design.Reader, l1: f64, opts: Options, point: *Point) !void {
        const threshold = opts.tolerance * @max(1, self.cols[0].norm);
        for (0..opts.max_iterations + 1) |iteration| {
            var kkt: f64 = 0;
            var intercept: Sum = .{};
            intercept.add(self.cols[0].mean);
            for (self.cols[1..], 1..) |c, j| {
                const b = self.beta[j] * c.norm;
                const g = self.grad[j].total();
                const violation = if (b == 0) @max(0, @abs(g) - l1) else @abs(g + opts.l2 * b + std.math.copysign(l1, b));
                kkt = @max(kkt, violation);
                const v = soft(b - self.step * g, self.step * l1) / (1 + self.step * opts.l2);
                self.next[j] = if (c.norm > 0) v / c.norm else 0;
                if (!std.math.isFinite(self.next[j])) return error.Overflow;
                intercept.add(-c.mean * self.next[j]);
            }
            if (kkt <= threshold) {
                point.kkt = kkt;
                point.iterations = iteration;
                point.sse = self.sse;
                return;
            }
            if (iteration == opts.max_iterations) break;
            self.next[0] = intercept.total();
            const sse = try gradient(rows, self.cols, self.next, self.trial);
            // Check the exact directional curvature of this quadratic,
            // avoiding cancellation from subtracting nearly equal SSEs.
            var curvature: Sum = .{};
            var norm: Sum = .{};
            for (self.cols[1..], 1..) |c, j| {
                const d = (self.next[j] - self.beta[j]) * c.norm;
                curvature.add(d * (self.trial[j].total() - self.grad[j].total()));
                norm.add(d * d);
            }
            if (!std.math.isFinite(curvature.total()) or !std.math.isFinite(norm.total())) return error.Overflow;
            if (self.step * curvature.total() > (1 + 1e-8) * norm.total()) {
                self.step *= 0.5;
                continue;
            }
            std.mem.swap([]f64, &self.beta, &self.next);
            std.mem.swap([]Sum, &self.grad, &self.trial);
            self.sse = sse;
        }
        return error.NotConverged;
    }
};

fn run(source: *design.Reader, path: *Path, opts: Options, fold: ?usize) !void {
    var rows = source.*;
    rows.mask = if (fold) |i| try path.split.fold(i, false) else path.split.subset(.train);
    const a = path.a;
    const p = rows.width;
    const cols = try a.alloc(Column, p);
    defer a.free(cols);
    const scale = try center(&rows, cols);
    const size = try std.math.mul(usize, p, 2);
    const b = try a.alloc(f64, size);
    defer a.free(b);
    @memset(b, 0);
    b[0] = cols[0].mean;
    const g = try a.alloc(Sum, size);
    defer a.free(g);
    var solver = Solver{ .cols = cols, .beta = b[0..p], .next = b[p..], .grad = g[0..p], .trial = g[p..], .sse = try gradient(&rows, cols, b[0..p], g[0..p]) };
    var best = std.math.inf(f64);
    for (path.points, 0..) |*point, j| {
        try solver.solve(&rows, point.l1 / scale, opts, point);
        if (fold) |i| {
            const held = try validation.score(source, try path.split.fold(i, true), .gaussian_identity, solver.beta);
            point.cv_sse = (point.cv_sse orelse 0) + held.sse;
            if (!std.math.isFinite(point.cv_sse.?)) return error.Overflow;
            continue;
        }
        if (opts.choose == .validate) point.validation_loss = try validation.score(source, path.split.subset(.validate), .gaussian_identity, solver.beta);
        const score = switch (opts.choose) {
            .last => 0,
            .validate => point.validation_loss.?.ase(),
            .cv => point.cv_sse.?,
        };
        if (j == 0 or opts.choose == .last or score < best - 1e-12 * @max(1, @abs(best))) {
            best = score;
            path.chosen = j;
            @memcpy(path.beta, solver.beta);
        }
    }
}

pub fn fit(source: *design.Reader, opts: Options) !Path {
    if (!source.plan.intercept) return error.InterceptRequired;
    if (source.hasOffset() or source.plan.trials != null) return error.InvalidFamily;
    if (opts.l1.len == 0 or !std.math.isFinite(opts.l2) or opts.l2 < 0) return error.InvalidPenalty;
    if (!(opts.tolerance > 0 and opts.tolerance < 1) or opts.max_iterations == std.math.maxInt(usize)) return error.InvalidTolerance;
    if (opts.choose == .validate and opts.partition.roles == null) return error.InvalidRole;
    if (opts.choose == .cv and opts.partition.folds == null) return error.InvalidFold;
    for (opts.l1, 0..) |l1, i| {
        if (!std.math.isFinite(l1) or l1 < 0 or (i > 0 and l1 >= opts.l1[i - 1])) return error.InvalidPenalty;
    }
    const split = try opts.partition.prepare(source);
    defer source.rewind();
    const a = source.budget.allocator();
    const points = try a.alloc(Point, opts.l1.len);
    errdefer a.free(points);
    for (points, opts.l1) |*point, l1| point.* = .{ .l1 = l1 };
    const beta = try a.alloc(f64, source.width);
    errdefer a.free(beta);
    var path = Path{ .a = a, .source_id = source.id, .split = split, .points = points, .beta = beta };
    if (opts.choose == .cv) {
        for (0..opts.partition.folds.?.count()) |i| try run(source, &path, opts, i);
    }
    try run(source, &path, opts, null);
    return path;
}
