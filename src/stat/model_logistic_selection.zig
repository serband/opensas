//! Score tests for LOGISTIC entry and joint Wald tests for removal.
//! Reuse the sparse information matrix. Excluded columns are unit pivots.
const std = @import("std");
const design = @import("design_reader.zig");
const terms = @import("model_terms.zig");
const Information = @import("sparse_information.zig").Information;
const reg = @import("reg_fit.zig");
const Test = @import("model_comparison.zig").Test;
const Family = @import("glm_family.zig").Family;

pub fn change(rows: *design.Reader, current: []const f64, candidate: []const bool, enter: bool, df: usize) !Test {
    const a = rows.budget.allocator();
    const p = rows.width;
    const skip = try a.alloc(bool, p);
    defer a.free(skip);
    @memset(skip, true);
    skip[0] = false;
    for (candidate, 0..) |on, i| {
        const term = terms.get(rows.plan, rows.blocks, i);
        @memset(skip[term.start..][0..term.width], !on);
    }
    var info = try Information.init(a, p);
    defer info.deinit();
    const rhs = try a.alloc(f64, p);
    defer a.free(rhs);
    const work = try a.alloc(f64, p);
    defer a.free(work);
    @memset(rhs, 0);
    var total: reg.Sum = .{};
    rows.rewind();
    defer rows.rewind();
    const family: Family = .binomial_logit;
    while (try rows.nextSparse()) |row| {
        const point = try family.evaluate(row.y, row.trials, row.linearPredictor(current));
        const w = row.mass() * point.information;
        try info.update(row.entries, w, skip);
        // Project the departing part of the linear predictor on the
        // retained columns. Its residual norm is the Wald quadratic form.
        var removed: reg.Sum = .{};
        if (!enter) {
            for (row.entries) |e| if (skip[e.column]) {
                removed.add(e.value * current[e.column]);
            };
            total.add(w * removed.total() * removed.total());
        }
        const score = if (enter) row.mass() * point.score else w * removed.total();
        for (row.entries) |e| if (!skip[e.column]) {
            rhs[e.column] += e.value * score;
        };
    }
    for (skip, info.diagonal) |off, *d| if (off) {
        d.* = 1;
    };
    try info.factor(work);
    @memcpy(work, rhs);
    try info.solve(work);
    // At the restricted optimum the nuisance scores vanish. Solving
    // the enlarged system includes the nuisance adjustment for entry.
    const q = reg.dot(rhs, work);
    const chi = if (enter) q else total.total() - q;
    if (!std.math.isFinite(chi) or chi < -1e-10 * @max(1, total.total())) return error.InvalidComparison;
    const value = @max(0, chi);
    const prob = if (value == 0) 1 else @import("logistic_fit.zig").chiTail(value, df);
    if (!std.math.isFinite(prob)) return error.InvalidComparison;
    return .{ .df = df, .residual_df = null, .statistic = value, .p_value = prob, .ss = null };
}
