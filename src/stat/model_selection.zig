//! Select entire model effects, never individual dummy columns.
//! Candidate fits share one source, mask and set of CLASS indexes.
const std = @import("std");
const design = @import("design_reader.zig");
const cmp = @import("model_comparison.zig");
const terms = @import("model_terms.zig");
const Model = @import("fitted_model.zig").Model;

pub const Options = struct {
    direction: enum { forward, backward, stepwise } = .stepwise,
    criterion: enum { pvalue, aic, aicc, bic } = .pvalue,
    convention: design.likelihood_stats.Convention = .genmod,
    entry: ?f64 = null,
    stay: ?f64 = null,
    forced: []const usize = &.{},
    hierarchy: bool = true,
    max_steps: ?usize = null,

    fn entryThreshold(self: Options) f64 {
        return self.entry orelse if (self.direction == .forward) @as(f64, 0.50) else 0.15;
    }

    fn stayThreshold(self: Options) f64 {
        return self.stay orelse if (self.direction == .backward) @as(f64, 0.10) else 0.15;
    }

    fn score(self: Options, snap: cmp.Snapshot) !f64 {
        if (self.criterion == .pvalue) return 0;
        const c = snap.criteria orelse return error.LikelihoodUnavailable;
        return switch (self.criterion) {
            .aic => c.aic,
            .aicc => c.aicc orelse return error.InsufficientObservations,
            .bic => c.bic,
            .pvalue => unreachable,
        };
    }
};

pub const Step = struct {
    index: usize,
    entered: bool,
    comparison: cmp.Test,
    fit: cmp.Snapshot,
    score: f64,
};

pub const Result = struct {
    a: std.mem.Allocator,
    source_id: usize,
    method: Model.Method,
    active: []bool,
    steps: std.ArrayList(Step) = .empty,
    initial: cmp.Snapshot,
    final: cmp.Snapshot,

    pub fn deinit(self: *Result) void {
        self.a.free(self.active);
        self.steps.deinit(self.a);
        self.* = undefined;
    }

    /// The saved model only needs selected predictors for scoring.
    /// Refit with the original missing-data mask during training.
    pub fn refit(self: *const Result, source: *design.Reader) !Model {
        if (source.id != self.source_id) return error.SchemaMismatch;
        const plan = source.plan;
        var arena = std.heap.ArenaAllocator.init(self.a);
        defer arena.deinit();
        const a = arena.allocator();
        var nums: std.ArrayList(usize) = .empty;
        var classes: std.ArrayList(design.Effect) = .empty;
        var interactions: std.ArrayList(design.Interaction) = .empty;
        const start = plan.numeric.len + plan.classes.len;
        for (self.active, 0..) |keep, i| {
            if (!keep) continue;
            if (i < plan.numeric.len) {
                try nums.append(a, plan.numeric[i]);
            } else if (i < start) {
                try classes.append(a, plan.classes[i - plan.numeric.len]);
            } else try interactions.append(a, plan.interactions[i - start]);
        }
        var selected = plan;
        selected.numeric = nums.items;
        selected.classes = classes.items;
        selected.interactions = interactions.items;
        var model = try Model.trainFor(source.budget, source.input, selected, source, self.method);
        errdefer model.deinit();
        if (model.fit.rows != self.final.rows or model.fit.n != self.final.n or model.fit.rank != self.final.rank)
            return error.IncompleteRead;
        return model;
    }
};

/// Ties keep the first term in model order. In stepwise selection, test
/// removals before another entry. Information criteria must improve.
const Workspace = struct { current: []f64, candidate: []f64, best: []f64 };

fn choose(source: *design.Reader, result: *Result, options: Options, enter: bool, work: Workspace) !?Step {
    const current = result.final;
    const baseline = try options.score(current);
    var best: ?Step = null;
    for (result.active, 0..) |*active, i| {
        if (active.* == enter or std.mem.indexOfScalar(usize, options.forced, i) != null) continue;
        if (options.hierarchy and !terms.legal(source.plan, source.blocks, result.active, i)) continue;
        active.* = enter;
        defer active.* = !enter;
        const candidate = try cmp.trial(source, result.active, result.method, options.convention, work.candidate);
        const test_result = if (enter) try cmp.compare(source, current, candidate, candidate, work.current, work.candidate) else try cmp.compare(source, candidate, current, current, work.candidate, work.current);
        if (test_result.df == 0) continue;
        const score = if (options.criterion == .pvalue) blk: {
            const p = test_result.p_value orelse return error.UndefinedTest;
            if (if (enter) p > options.entryThreshold() else p <= options.stayThreshold()) continue;
            break :blk p;
        } else blk: {
            const value = options.score(candidate) catch |err| switch (err) {
                error.InsufficientObservations => continue,
                else => return err,
            };
            if (value >= baseline - 1e-12 * @max(1, @abs(baseline))) continue;
            break :blk value;
        };
        if (best) |prev| {
            if (if (!enter and options.criterion == .pvalue) score <= prev.score else score >= prev.score) continue;
        }
        @memcpy(work.best, work.candidate);
        best = .{ .index = i, .entered = enter, .comparison = test_result, .fit = candidate, .score = score };
    }
    return best;
}

pub fn select(source: *design.Reader, method: Model.Method, options: Options) !Result {
    if (!source.plan.intercept) return error.InterceptRequired;
    const entry = options.entryThreshold();
    const stay = options.stayThreshold();
    if (!(entry >= 0 and entry <= 1 and stay >= 0 and stay <= 1) or
        (options.direction == .stepwise and options.criterion == .pvalue and entry > stay)) return error.InvalidThreshold;
    // Pearson estimates are model-dependent quasi-likelihood scales.
    if (method == .glm and method.glm.dispersion == .pearson) return error.InvalidDispersion;
    if (options.convention != .genmod and (method != .glm or method.glm.family != .binomial_logit)) return error.InvalidFamily;
    if (method == .glm and method.glm.rank_policy != .full) return error.InvalidRankPolicy;
    const n = terms.count(source.plan);
    const a = source.budget.allocator();
    const active = try a.alloc(bool, n);
    errdefer a.free(active);
    @memset(active, options.direction == .backward);
    for (options.forced) |i| {
        if (i >= n) return error.InvalidEffect;
        active[i] = true;
    }
    if (options.hierarchy) for (active, 0..) |flag, i| {
        if (flag) {
            const child = terms.get(source.plan, source.blocks, i);
            for (active, 0..) |parent, j| if (!parent and terms.contains(child, terms.get(source.plan, source.blocks, j))) return error.InvalidHierarchy;
        }
    };
    const width = if (method == .least_squares) source.width else 0;
    const buffer = try a.alloc(f64, try std.math.mul(usize, 3, width));
    defer a.free(buffer);
    const work = Workspace{ .current = buffer[0..width], .candidate = buffer[width..][0..width], .best = buffer[2 * width ..] };
    const start = try cmp.trial(source, active, method, options.convention, work.current);
    _ = try options.score(start);
    var result = Result{ .a = a, .source_id = source.id, .method = method, .active = active, .initial = start, .final = start };
    errdefer result.steps.deinit(a);
    const limit = options.max_steps orelse 4 *| n;
    while (true) {
        var next: ?Step = null;
        if (options.direction != .forward) next = try choose(source, &result, options, false, work);
        if (next == null and options.direction != .backward) next = try choose(source, &result, options, true, work);
        const step = next orelse break;
        if (result.steps.items.len >= limit) return error.StepLimit;
        try result.steps.append(a, step);
        @memcpy(work.current, work.best);
        active[step.index] = step.entered;
        result.final = step.fit;
    }
    return result;
}
