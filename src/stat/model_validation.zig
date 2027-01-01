//! Score a fixed set of model columns on held-out observations. Each
//! fold fits independently, sharing only the design and complete-case rule.
const std = @import("std");
const partition = @import("model_partition.zig");
const design = @import("design_reader.zig");
const cmp = @import("model_comparison.zig");
const Method = @import("fitted_model.zig").Model.Method;
const Sum = @import("reg_fit.zig").Sum;
const Family = @import("glm_family.zig").Family;

pub const Loss = struct {
    rows: usize,
    mass: f64,
    sse: f64,

    pub fn ase(self: Loss) f64 {
        return self.sse / self.mass;
    }
};

/// Return the weighted squared prediction error. Grouped binomial
/// observations use trial-weighted squared errors of event proportions.
pub fn score(source: *design.Reader, mask: partition.Mask, family: Family, beta: []const f64) !Loss {
    if (source.width != beta.len or source.projection != null) return error.SchemaMismatch;
    var rows = source.*;
    rows.mask = mask;
    rows.rewind();
    defer source.rewind();
    var loss: Sum = .{};
    var mass: Sum = .{};
    var count: usize = 0;
    while (try rows.nextSparse()) |row| {
        try family.validate(row.y, row.trials);
        const mu = (try family.response(row.linearPredictor(beta))).mean;
        const d = row.y / row.trials - mu;
        const w = row.mass() * row.trials;
        loss.add(w * d * d);
        mass.add(w);
        count += 1;
    }
    if (count == 0) return error.EmptyPartition;
    if (!std.math.isFinite(loss.total()) or !std.math.isFinite(mass.total()) or !(mass.total() > 0)) return error.Overflow;
    return .{ .sse = loss.total(), .mass = mass.total(), .rows = count };
}

pub fn familyOf(method: Method) Family {
    return switch (method) {
        .least_squares => .gaussian_identity,
        .glm => |options| options.family,
    };
}

pub fn crossValidate(source: *design.Reader, split: partition.Split, active: []const bool, method: Method, rank: usize) !Loss {
    const folds = split.plan.folds orelse return error.InvalidFold;
    const a = source.budget.allocator();
    const beta = try a.alloc(f64, source.width);
    defer a.free(beta);
    defer source.rewind();
    var total: Sum = .{};
    var mass: Sum = .{};
    var count: usize = 0;
    for (0..folds.count()) |i| {
        var training = source.*;
        training.mask = try split.fold(i, false);
        const fit = try cmp.trial(&training, active, method, .genmod, beta);
        if (fit.rank != rank) return error.FoldRankLoss;
        const held = try score(source, try split.fold(i, true), familyOf(method), beta);
        if (fit.rows + held.rows != split.training_rows) return error.IncompleteRead;
        total.add(held.sse);
        mass.add(held.mass);
        count += held.rows;
    }
    if (count != split.training_rows) return error.IncompleteRead;
    if (!std.math.isFinite(total.total()) or !std.math.isFinite(mass.total())) return error.Overflow;
    return .{ .sse = total.total(), .mass = mass.total(), .rows = count };
}
