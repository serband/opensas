//! Select entire model effects, never individual dummy columns.
//! Candidate fits share one source, mask and set of CLASS indexes.
const std = @import("std");
const design = @import("design_reader.zig");
const cmp = @import("model_comparison.zig");
const terms = @import("model_terms.zig");
const Model = @import("fitted_model.zig").Model;

const partition = @import("model_partition.zig");
const validation = @import("model_validation.zig");

pub const Hierarchy = enum {
    none,
    single,
    single_class,
    multiple,
    multiple_class,

    fn requires(self: Hierarchy, child: terms.Term, parent: terms.Term) bool {
        return switch (self) {
            .none => false,
            .single, .multiple => terms.contains(child, parent),
            // SINGLECLASS still requires the continuous parent of
            // a mixed interaction. Only purely numeric children are free.
            .single_class, .multiple_class => child.classes.len > 0 and terms.contains(child, parent),
        };
    }
};

pub const Criterion = enum { pvalue, aic, aicc, bic, validate, cv };
pub const Choice = enum { last, aic, aicc, bic, validate, cv };
pub const Stop = enum { automatic, none, aic, aicc, bic, validate, cv };
pub const Reason = enum { exhausted, threshold, no_improvement, steps };

pub const Options = struct {
    direction: enum { forward, backward, stepwise } = .stepwise,
    criterion: Criterion = .pvalue,
    convention: design.likelihood_stats.Convention = .genmod,
    entry: ?f64 = null,
    stay: ?f64 = null,
    forced: []const usize = &.{},
    /// INCLUDE locks a prefix. START also admits removable terms.
    include: usize = 0,
    start: ?usize = null,
    hierarchy: bool = true,
    policy: ?Hierarchy = null,
    /// STEPS returns a valid partial path. max_steps is a safety limit.
    steps: ?usize = null,
    max_steps: ?usize = null,
    stop: Stop = .automatic,
    choose: Choice = .last,
    partition: partition.Plan = .{},

    fn rule(self: Options) Hierarchy {
        return self.policy orelse if (self.hierarchy) .single else .none;
    }

    fn locked(self: Options, i: usize) bool {
        return i < self.include or std.mem.indexOfScalar(usize, self.forced, i) != null;
    }

    fn entryThreshold(self: Options) f64 {
        return self.entry orelse if (self.direction == .forward) @as(f64, 0.50) else 0.15;
    }

    fn stayThreshold(self: Options) f64 {
        return self.stay orelse if (self.direction == .backward) @as(f64, 0.10) else 0.15;
    }

    fn needs(self: Options, comptime tag: []const u8) bool {
        return self.criterion == @field(Criterion, tag) or self.choose == @field(Choice, tag) or self.stop == @field(Stop, tag);
    }
};

pub const Measures = struct {
    validation_loss: ?validation.Loss = null,
    cv_loss: ?validation.Loss = null,

    fn compute(rows: *design.Reader, split: partition.Split, opts: Options, method: Model.Method, active: []const bool, beta: []const f64, rank: usize) !Measures {
        var result: Measures = .{};
        if (opts.needs("validate")) result.validation_loss = try validation.score(rows, split.subset(.validate), validation.familyOf(method), beta);
        if (opts.needs("cv")) result.cv_loss = try validation.crossValidate(rows, split, active, method, rank);
        return result;
    }

    fn value(self: Measures, fit: cmp.Snapshot, key: anytype) !f64 {
        if (key == .validate) return self.validation_loss.?.ase();
        if (key == .cv) return self.cv_loss.?.sse;
        const c = fit.criteria orelse return error.LikelihoodUnavailable;
        return switch (key) {
            .aic => c.aic,
            .aicc => c.aicc orelse return error.InsufficientObservations,
            .bic => c.bic,
            else => unreachable,
        };
    }
};

pub const Step = struct {
    index: usize,
    entered: bool,
    /// Actual effects in this step, including hierarchy companions.
    effects: []const usize = &.{},
    comparison: cmp.Test,
    fit: cmp.Snapshot,
    score: f64,
    measures: Measures,
};

pub const Result = struct {
    a: std.mem.Allocator,
    source_id: usize,
    method: Model.Method,
    active: []bool,
    steps: std.ArrayList(Step) = .empty,
    initial: cmp.Snapshot,
    final: cmp.Snapshot,
    initial_measures: Measures,
    chosen: usize = 0,
    reason: Reason = .exhausted,
    split: partition.Split,

    pub fn deinit(self: *Result) void {
        self.a.free(self.active);
        for (self.steps.items) |step| self.a.free(step.effects);
        self.steps.deinit(self.a);
        self.* = undefined;
    }

    pub fn measures(self: *const Result) Measures {
        return if (self.chosen == 0) self.initial_measures else self.steps.items[self.chosen - 1].measures;
    }

    /// Test rows never participate in the search. Score them only after
    /// the model has been chosen and refitted on the training subset.
    pub fn assess(self: *const Result, source: *design.Reader, role: partition.Role) !validation.Loss {
        if (source.id != self.source_id or source.mask != null or source.projection != null) return error.SchemaMismatch;
        var training = source.*;
        training.mask = self.split.subset(.train);
        const beta = try self.a.alloc(f64, source.width);
        defer self.a.free(beta);
        _ = try cmp.trial(&training, self.active, self.method, .genmod, beta);
        return validation.score(source, self.split.subset(role), validation.familyOf(self.method), beta);
    }

    /// The saved model only needs selected predictors for scoring.
    /// Refit with the original missing-data mask during training.
    pub fn refit(self: *const Result, source: *design.Reader) !Model {
        if (source.id != self.source_id or source.mask != null or source.projection != null) return error.SchemaMismatch;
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
        var training = source.*;
        training.mask = self.split.subset(.train);
        var model = try Model.trainFor(source.budget, source.input, selected, &training, self.method);
        errdefer model.deinit();
        if (model.fit.rows != self.final.rows or model.fit.n != self.final.n or model.fit.rank != self.final.rank)
            return error.IncompleteRead;
        return model;
    }
};

/// Generate a complete move without changing the accepted model. A
/// composite move cannot displace a forced descendant.
fn move(rows: *const design.Reader, opts: Options, active: []const bool, i: usize, candidate: []bool) bool {
    const rule = opts.rule();
    @memcpy(candidate, active);
    candidate[i] = !active[i];
    if (rule == .none) return true;
    const term = terms.get(rows.plan, rows.blocks, i);
    for (active, 0..) |on, j| {
        if (on != active[i] or i == j) continue;
        const other = terms.get(rows.plan, rows.blocks, j);
        if (!(if (on) rule.requires(other, term) else rule.requires(term, other))) continue;
        if (rule == .single or rule == .single_class or opts.locked(j)) return false;
        candidate[j] = !on;
    }
    return true;
}

fn improves(value: f64, baseline: f64) bool {
    return value < baseline - 1e-12 * @max(1, @abs(baseline));
}

const Workspace = struct {
    current: []f64,
    candidate: []f64,
    best: []f64,
    mask: []bool,
    best_mask: []bool,
};

fn choose(rows: *design.Reader, result: *Result, opts: Options, enter: bool, work: Workspace) !?Step {
    const current = result.final;
    var best: ?Step = null;
    for (result.active, 0..) |active, i| {
        if (active == enter or opts.locked(i) or !move(rows, opts, result.active, i, work.mask)) continue;
        const candidate = try cmp.trial(rows, work.mask, result.method, opts.convention, work.candidate);
        if (candidate.rank == current.rank) continue;
        const comparison = if (opts.convention != .genmod)
            try @import("model_logistic_selection.zig").change(rows, work.current, work.mask, enter, @max(current.rank, candidate.rank) - @min(current.rank, candidate.rank))
        else if (enter)
            try cmp.compare(rows, current, candidate, candidate, work.current, work.candidate)
        else
            try cmp.compare(rows, candidate, current, current, work.candidate, work.current);
        const measures = if (opts.criterion == .validate or opts.criterion == .cv)
            try Measures.compute(rows, result.split, opts, result.method, work.mask, work.candidate, candidate.rank)
        else
            Measures{};
        const score = if (opts.criterion == .pvalue)
            comparison.p_value orelse return error.UndefinedTest
        else
            measures.value(candidate, opts.criterion) catch |err| switch (err) {
                error.InsufficientObservations => continue,
                else => return err,
            };
        if (best) |prev| {
            if (if (!enter and opts.criterion == .pvalue) score <= prev.score else score >= prev.score) continue;
        }
        @memcpy(work.best, work.candidate);
        @memcpy(work.best_mask, work.mask);
        best = .{ .index = i, .entered = enter, .comparison = comparison, .fit = candidate, .score = score, .measures = measures };
    }
    var step = best orelse return null;
    if (opts.stop == .automatic and opts.criterion == .pvalue) {
        if (if (enter) step.score > opts.entryThreshold() else step.score <= opts.stayThreshold()) {
            result.reason = .threshold;
            return null;
        }
    }
    if (opts.criterion != .validate and opts.criterion != .cv)
        step.measures = try Measures.compute(rows, result.split, opts, result.method, work.best_mask, work.best, step.fit.rank);
    if (opts.stop == .automatic and opts.criterion != .pvalue) {
        if (!improves(step.score, try result.measures().value(current, opts.criterion))) {
            result.reason = .no_improvement;
            return null;
        }
    } else if (opts.stop != .automatic and opts.stop != .none) {
        if (!improves(try step.measures.value(step.fit, opts.stop), try result.measures().value(current, opts.stop))) {
            result.reason = .no_improvement;
            return null;
        }
    }
    return step;
}

pub fn select(source: *design.Reader, method: Model.Method, options: Options) !Result {
    if (!source.plan.intercept) return error.InterceptRequired;
    const entry = options.entryThreshold();
    const stay = options.stayThreshold();
    if (!(entry >= 0 and entry <= 1 and stay >= 0 and stay <= 1) or
        (options.direction == .stepwise and options.criterion == .pvalue and entry > stay)) return error.InvalidThreshold;
    if (options.direction == .stepwise and options.stop == .none) return error.InvalidStop;
    if (options.needs("validate") and options.partition.roles == null) return error.InvalidRole;
    if (options.needs("cv") and options.partition.folds == null) return error.InvalidFold;
    if (method == .glm and method.glm.dispersion == .pearson) return error.InvalidDispersion;
    if (options.convention != .genmod and (method != .glm or method.glm.family != .binomial_logit)) return error.InvalidFamily;
    if (method == .glm and method.glm.rank_policy != .full) return error.InvalidRankPolicy;
    if (method == .glm and method.glm.firth) return error.InvalidComparison;
    const n = terms.count(source.plan);
    const prefix = options.start orelse if (options.direction == .backward) n else options.include;
    if (prefix > n or prefix < options.include) return error.InvalidEffect;
    const a = source.budget.allocator();
    const active = try a.alloc(bool, n);
    errdefer a.free(active);
    for (active, 0..) |*flag, i| flag.* = i < prefix;
    for (options.forced) |i| {
        if (i >= n) return error.InvalidEffect;
        active[i] = true;
    }
    if (options.rule() != .none) for (active, 0..) |flag, i| {
        if (flag) {
            const child = terms.get(source.plan, source.blocks, i);
            for (active, 0..) |parent, j| if (!parent and options.rule().requires(child, terms.get(source.plan, source.blocks, j))) return error.InvalidHierarchy;
        }
    };
    const split = try options.partition.prepare(source);
    var rows = source.*;
    rows.mask = split.subset(.train);
    defer source.rewind();
    const width = rows.width;
    const buffer = try a.alloc(f64, try std.math.mul(usize, 3, width));
    defer a.free(buffer);
    const masks = try a.alloc(bool, try std.math.mul(usize, 3, n));
    defer a.free(masks);
    const work = Workspace{
        .current = buffer[0..width],
        .candidate = buffer[width..][0..width],
        .best = buffer[2 * width ..],
        .mask = masks[0..n],
        .best_mask = masks[n..][0..n],
    };
    const chosen = masks[2 * n ..];
    @memcpy(chosen, active);
    const start = try cmp.trial(&rows, active, method, options.convention, work.current);
    const measures = try Measures.compute(&rows, split, options, method, active, work.current, start.rank);
    if (options.criterion != .pvalue) _ = try measures.value(start, options.criterion);
    var result = Result{ .a = a, .source_id = source.id, .method = method, .active = active, .initial = start, .final = start, .split = split, .initial_measures = measures };
    errdefer {
        for (result.steps.items) |s| a.free(s.effects);
        result.steps.deinit(a);
    }
    const limit = options.max_steps orelse 4 *| n;
    var best_index: usize = 0;
    var best = if (options.choose != .last) try measures.value(start, options.choose) else 0;
    while (true) {
        if (options.steps == result.steps.items.len) {
            result.reason = .steps;
            break;
        }
        result.reason = .exhausted;
        var next: ?Step = null;
        if (options.direction != .forward) next = try choose(&rows, &result, options, false, work);
        if (next == null and options.direction != .backward) next = try choose(&rows, &result, options, true, work);
        var step = next orelse break;
        if (result.steps.items.len >= limit) return error.StepLimit;
        var changes: std.ArrayList(usize) = .empty;
        defer changes.deinit(a);
        for (active, work.best_mask, 0..) |before, after, j| if (before != after) try changes.append(a, j);
        try result.steps.ensureUnusedCapacity(a, 1);
        step.effects = try changes.toOwnedSlice(a);
        result.steps.appendAssumeCapacity(step);
        @memcpy(work.current, work.best);
        @memcpy(active, work.best_mask);
        result.final = step.fit;
        result.chosen = result.steps.items.len;
        if (options.choose != .last) {
            const score = try step.measures.value(step.fit, options.choose);
            if (improves(score, best)) {
                best = score;
                best_index = result.chosen;
                @memcpy(chosen, active);
            }
        }
    }
    if (options.choose != .last) {
        @memcpy(active, chosen);
        result.chosen = best_index;
        result.final = if (best_index == 0) start else result.steps.items[best_index - 1].fit;
    }
    return result;
}
