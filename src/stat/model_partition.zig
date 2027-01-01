//! Deterministic membership over eligible physical observations. Replicates
//! represented by FREQ always stay together. No row-to-fold array is stored.
const std = @import("std");
const Observation = @import("data_selection.zig").Observation;
const design = @import("design_reader.zig");

pub const Role = enum { train, validate, testing };
pub const Roles = struct {
    column: usize,
    train: f64 = 0,
    validate: f64 = 1,
    test_value: f64 = 2,

    fn get(self: Roles, obs: Observation) !Role {
        const v = obs.cells[self.column].num;
        if (v == self.train) return .train;
        if (v == self.validate) return .validate;
        if (v == self.test_value) return .testing;
        return error.InvalidRole;
    }
};

pub const Folds = union(enum) {
    split: usize,
    block: usize,
    /// Explicit one-based numeric fold labels.
    index: struct { column: usize, count: usize },
    seeded: struct { seed: u64, count: usize },

    pub fn count(self: Folds) usize {
        return switch (self) {
            .split, .block => |n| n,
            inline .index, .seeded => |v| v.count,
        };
    }

    fn assign(self: Folds, obs: Observation, position: usize, total: usize) !usize {
        const n = self.count();
        return switch (self) {
            .split => position % n,
            .block => blk: {
                // SAS distributes the remainder to the first blocks.
                const width = total / n;
                const cut = (total % n) * (width + 1);
                break :blk if (position < cut) position / (width + 1) else total % n + (position - cut) / width;
            },
            .index => |v| blk: {
                const label = obs.cells[v.column].num;
                if (!(label >= 1 and label <= @as(f64, @floatFromInt(n))) or label != @trunc(label)) return error.InvalidFold;
                break :blk @as(usize, @intFromFloat(label)) - 1;
            },
            .seeded => |v| blk: {
                const id = std.mem.nativeToLittle(u64, obs.source_number);
                break :blk @intCast(std.hash.Wyhash.hash(v.seed, std.mem.asBytes(&id)) % n);
            },
        };
    }
};

pub const Plan = struct {
    roles: ?Roles = null,
    folds: ?Folds = null,

    pub fn prepare(self: Plan, rows: *design.Reader) !Split {
        if (rows.projection != null or rows.mask != null) return error.SchemaMismatch;
        const columns = rows.input.descriptor.columns.items;
        if (self.roles) |r| {
            if (r.column >= columns.len or columns[r.column].type != .num) return error.InvalidRole;
            if (!std.math.isFinite(r.train) or !std.math.isFinite(r.validate) or !std.math.isFinite(r.test_value) or
                r.train == r.validate or r.train == r.test_value or r.validate == r.test_value) return error.InvalidRole;
        }
        var result = Split{ .plan = self };
        if (self.folds) |folds| {
            if (folds.count() < 2) return error.InvalidFold;
            if (folds == .index) {
                const slot = folds.index.column;
                if (slot >= columns.len or columns[slot].type != .num) return error.InvalidFold;
            }
            rows.rewind();
            defer rows.rewind();
            while (try rows.nextPopulation(false)) |obs| {
                if (self.roles) |r| if (try r.get(obs) != .train) continue;
                if (folds == .index) _ = try folds.assign(obs, result.training_rows, 0);
                result.training_rows += 1;
            }
            if (result.training_rows < folds.count()) return error.InvalidFold;
        }
        // A fixed design is reusable only when the training subset
        // contains every declared CLASS level and encoded crossing.
        if (self.roles != null) try checkLevels(rows, result.subset(.train));
        if (self.folds) |folds| {
            if (hasClasses(rows.plan)) {
                for (0..folds.count()) |i| try checkLevels(rows, try result.fold(i, false));
            }
        }
        return result;
    }
};

fn hasClasses(plan: design.Plan) bool {
    if (plan.classes.len != 0) return true;
    for (plan.interactions) |term| if (term.classes.len != 0) return true;
    return false;
}

fn checkLevels(source: *design.Reader, mask: Mask) !void {
    if (!hasClasses(source.plan)) return;
    const a = source.budget.allocator();
    var rows = source.*;
    rows.mask = mask;
    rows.rewind();
    defer source.rewind();
    // Include omitted references. Otherwise a reference chosen from the
    // validation data alone would still change the training coding.
    var levels: std.ArrayList(design.Effect) = .empty;
    defer levels.deinit(a);
    try levels.appendSlice(a, rows.plan.classes);
    var size: usize = 0;
    for (rows.plan.interactions, rows.blocks) |term, block| {
        try levels.appendSlice(a, term.classes);
        if (term.classes.len > 1) size = try std.math.add(usize, size, block.width);
    }
    for (levels.items) |effect| size = try std.math.add(usize, size, effect.store.count);
    const seen = try a.alloc(bool, size);
    defer a.free(seen);
    @memset(seen, false);
    var remaining = size;
    while (try rows.nextPopulation(false)) |obs| {
        var pos: usize = 0;
        for (levels.items) |effect| {
            const j = try effect.store.lookup(obs.cells[effect.store.options.column]) orelse return error.MissingLevel;
            if (!seen[pos + j]) {
                seen[pos + j] = true;
                remaining -= 1;
            }
            pos += effect.store.count;
        }
        for (rows.plan.interactions, rows.blocks) |term, *block| {
            if (term.classes.len <= 1) continue;
            if (try rows.encoder().classOffset(term.classes, block, obs)) |j| {
                if (!seen[pos + j]) {
                    seen[pos + j] = true;
                    remaining -= 1;
                }
            }
            pos += block.width;
        }
        if (remaining == 0) return;
    }
    if (remaining != 0) return error.MissingTrainingLevel;
}

pub const Split = struct {
    plan: Plan,
    training_rows: usize = 0,

    pub fn subset(self: Split, role: Role) Mask {
        return .{ .split = self, .role = role };
    }

    pub fn fold(self: Split, i: usize, holdout: bool) !Mask {
        const folds = self.plan.folds orelse return error.InvalidFold;
        if (folds.count() < 2 or self.training_rows < folds.count() or i >= folds.count()) return error.InvalidFold;
        return .{ .split = self, .role = .train, .part = i, .holdout = holdout };
    }
};

pub const Mask = struct {
    split: Split,
    role: Role,
    part: ?usize = null,
    holdout: bool = false,
    position: usize = 0,

    pub fn accepts(self: *Mask, obs: Observation) !bool {
        const role = if (self.split.plan.roles) |r| try r.get(obs) else Role.train;
        if (role != self.role) return false;
        const i = self.part orelse return true;
        const j = try self.split.plan.folds.?.assign(obs, self.position, self.split.training_rows);
        self.position += 1;
        return (i == j) == self.holdout;
    }
};
