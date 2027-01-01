//! Statistical observations over the engine's existing batch scanner.
//! Roles, filters, BY and missing checks address the projected slots.
//! The caller owns the source and its lifetime. Row data expires on the
//! next pull. A replay reads the same source without expanding FREQ.
const std = @import("std");
const batch = @import("../engine/batch.zig");
const Budget = @import("../engine/budget.zig").Budget;
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;
pub const selection = @import("data_selection.zig");
pub const groups = @import("by_groups.zig");
pub const classes = @import("class_levels.zig");

pub const glm = @import("stream_glm.zig");
pub const profile = @import("model_profile.zig");
pub const robust = @import("model_robust.zig");
pub const design = @import("design_reader.zig");
pub const effects = @import("model_effects.zig");
pub const partition = @import("model_partition.zig");
pub const validation = @import("model_validation.zig");
pub const regularization = @import("model_regularization.zig");
pub const model_selection = @import("model_selection.zig");
pub const adjustments = @import("model_adjustments.zig");
pub const Slice = @import("model_slice.zig").Slice;
pub const margins = @import("model_margins.zig");
pub const FittedModel = @import("fitted_model.zig").Model;
pub const aggregate = @import("stat_aggregate.zig");
pub const ClassStore = @import("class_store.zig").Store;

pub const Plan = struct {
    columns: []const usize,
    roles: selection.Roles = .{},
    filter: batch.Filter = .all,
    max_batch: usize = 1024,
};

pub const Reader = struct {
    descriptor: Dataset,
    roles: selection.Roles,
    rows: batch.Rows,
    cells: []Value,

    /// The projection and role lists are borrowed for the reader's lifetime.
    /// Validate them before initializing the source projection or reading rows.
    pub fn open(budget: *Budget, source: batch.Source, plan: Plan) !Reader {
        const a = budget.allocator();
        const ds: *const Dataset = switch (source) {
            .memory => |input| if (input.work_file != null) return error.SchemaMismatch else input,
            .work => |input| if (input.work_file == null) return error.SchemaMismatch else input,
            .native => |input| input.dataset(),
            .xpt => |input| input.dataset,
            .staged => |input| input.ds,
        };
        if (plan.columns.len == 0) return error.SchemaMismatch;
        var descriptor = Dataset.init(a, ds.name);
        errdefer descriptor.columns.deinit(a);
        descriptor.sortseq_linguistic = ds.sortseq_linguistic;
        try descriptor.columns.ensureTotalCapacity(a, plan.columns.len);
        for (plan.columns) |ci| {
            if (ci >= ds.columns.items.len) return error.SchemaMismatch;
            descriptor.columns.appendAssumeCapacity(ds.columns.items[ci]);
        }
        const roles = plan.roles;
        for ([_][]const usize{ roles.analysis, roles.by, roles.id }) |indices| {
            for (indices) |slot| if (slot >= plan.columns.len) return error.SchemaMismatch;
        }
        for ([_]?usize{ roles.frequency, roles.weight }) |role| {
            if (role) |slot| {
                if (slot >= plan.columns.len or descriptor.columns.items[slot].type != .num) return error.SchemaMismatch;
            }
        }
        const schema = try batch.fileSchema(a, source, plan.columns);
        errdefer a.free(schema);
        const cells = try a.alloc(Value, plan.columns.len);
        errdefer a.free(cells);
        const scan = try a.create(batch.Scan);
        errdefer a.destroy(scan);
        scan.* = try batch.Scan.open(budget, source, .{ .columns = plan.columns, .schema = schema }, plan.filter, plan.max_batch);
        return .{ .descriptor = descriptor, .roles = roles, .rows = .{ .scan = scan }, .cells = cells };
    }

    pub fn deinit(self: *Reader) void {
        const a = self.descriptor.arena;
        const scan = self.rows.scan;
        const schema = scan.batch.projection.schema;
        scan.batch.deinit();
        a.destroy(scan);
        a.free(schema);
        a.free(self.cells);
        self.descriptor.columns.deinit(a);
        self.* = undefined;
    }

    pub fn rewind(self: *Reader) void {
        self.rows.rewind();
    }

    pub fn next(self: *Reader) !?selection.Observation {
        const number = try self.rows.nextNumbered(self.cells) orelse return null;
        return selection.Observation.init(self.cells, number, self.roles);
    }

    /// Use next() directly when BY membership precedes exclusions or
    /// when several variable pairs need their own missing-value masks.
    pub fn nextSelected(self: *Reader, policy: selection.Policy) !?selection.Observation {
        for (policy.missing_columns) |ci| if (ci >= self.cells.len) return error.SchemaMismatch;
        while (try self.next()) |row| {
            if (row.select(policy)) |selected| return selected;
        }
        return null;
    }
};

test "projected selection preserves physical numbers across filtered batches and replay" {
    const t = std.testing;
    const ds = try Dataset.createOwned(t.allocator, "sample");
    defer ds.deinit();
    for ([_][]const u8{ "id", "x", "y", "f", "w" }) |name|
        _ = try ds.addColumn(name, if (std.mem.eql(u8, name, "id")) .char else .num);
    ds.setLen("id", 4);
    for (0..5) |i| try ds.appendRow(&.{
        .{ .str = if (i == 2) "abc" else "def" },
        if (i < 2 or i == 3) Value.missing else .{ .num = 5 },
        if (i == 2) Value.specialMissing('A') else .{ .num = 7 },
        .{ .num = if (i == 2) 2.9 else 1_000_000_000 },
        .{ .num = if (i == 2) -4 else 0.5 },
    });

    var budget = Budget{ .parent = t.allocator, .limit = 256 * 1024 };
    defer std.debug.assert(budget.used == 0);
    var reader = try Reader.open(&budget, .{ .memory = ds }, .{
        .columns = &.{ 1, 2, 4, 3, 0 },
        .roles = .{ .analysis = &.{ 0, 1 }, .weight = 2, .frequency = 3, .id = &.{4} },
        .filter = .{ .present = 0 },
        .max_batch = 2,
    });
    defer reader.deinit();
    try t.expectEqualStrings("id", reader.descriptor.columns.items[4].name);
    const row = (try reader.next()).?;
    try t.expectEqual(3, row.source_number);
    try t.expectEqualStrings("abc", row.cells[4].str);
    try t.expectEqual(@as(u8, 'A'), Value.missingChar(row.cells[1].num));
    try t.expect(row.select(.{ .missing_columns = &.{ 0, 1 } }) == null);
    try t.expect(row.select(.{ .weight = .positive_only }) == null);
    const accepted = row.select(.{ .frequency = .truncate_positive, .weight = .clamp_negative }).?;
    try t.expectEqual(2, accepted.frequency.num);
    try t.expectEqual(0, accepted.weight.num);
    try t.expectEqual(2.9, row.frequency.num);
    try t.expectEqual(-4, row.weight.num);
    const positive = selection.Policy{ .weight = .positive_only, .frequency = .truncate_positive };
    const final = (try reader.nextSelected(positive)).?;
    try t.expectEqual(5, final.source_number);
    try t.expectEqual(1_000_000_000, final.frequency.num);
    try t.expectEqual(0.5, final.weight.num);
    try t.expect(try reader.next() == null);
    try t.expectEqual(3, reader.rows.scan.batches);
    reader.rewind();
    try t.expectEqual(5, (try reader.nextSelected(positive)).?.source_number);
    try t.expect(try reader.next() == null);
}

test "invalid roles and an insufficient budget leave the reader unstarted" {
    const t = std.testing;
    const ds = try Dataset.createOwned(t.allocator, "sample");
    defer ds.deinit();
    _ = try ds.addColumn("name", .char);
    ds.setLen("name", 200);
    var budget = Budget{ .parent = t.allocator, .limit = 4096 };
    const source = batch.Source{ .memory = ds };
    try t.expectError(error.SchemaMismatch, Reader.open(&budget, source, .{ .columns = &.{0}, .roles = .{ .frequency = 0 } }));
    try t.expectError(error.SchemaMismatch, Reader.open(&budget, source, .{ .columns = &.{0}, .roles = .{ .weight = 1 } }));
    try t.expectError(error.SchemaMismatch, Reader.open(&budget, source, .{ .columns = &.{3} }));
    try t.expectEqual(0, budget.used);
    budget.limit = 1;
    try t.expectError(error.OutOfMemory, Reader.open(&budget, source, .{ .columns = &.{0} }));
    try t.expect(budget.exceeded);
    try t.expectEqual(0, budget.used);
}

fn measureWork(count: usize) !usize {
    const t = std.testing;
    const work = @import("../engine/work.zig");
    const ct = @import("../engine/column_table.zig");
    const ds = try Dataset.createOwned(t.allocator, "work.sample");
    defer ds.deinit();
    _ = try ds.addColumn("group", .char);
    ds.setLen("group", 8);
    _ = try ds.addColumn("flag", .num);
    var budget = Budget{ .parent = t.allocator, .limit = 256 * 1024 };
    defer std.debug.assert(budget.used == 0);
    {
        var spool = work.Spool{};
        try spool.init(&budget, t.io, 16);
        defer spool.deinit();
        for (0..count) |i| {
            const raw = try spool.reserve();
            ct.writeCharPadded(raw[0..8], if (i % 5 == 0) "A" else "B");
            ct.writeF64(raw[8..], @floatFromInt(i % 3));
        }
        try spool.install(ds);
        try t.expect(ds.work_file != null);
    }

    budget.peak = 0;
    var reader = try Reader.open(&budget, .{ .work = ds }, .{ .columns = &.{ 0, 1 }, .roles = .{ .by = &.{0} } });
    defer reader.deinit();
    var by = try groups.Cursor.init(budget.allocator(), &reader.descriptor, reader.roles.by, &.{}, true);
    defer by.deinit();
    var d = @import("../diag.zig").Diagnostics.init(ds.arena);
    var levels = classes.Dictionary.init(budget.allocator(), reader.descriptor.columns.items[1], .{});
    defer levels.deinit();
    while (try reader.next()) |obs| {
        const i = obs.source_number - 1;
        try t.expectEqual(i % 5 < 2, try by.push(obs.cells, &d));
        _ = try levels.add(obs.cells[1], 1, i);
    }
    const sorted = try levels.seal(.internal, .internal);
    try t.expectEqual(3, sorted.len);
    try t.expectEqual(@as(f64, @floatFromInt(count)), sorted[0].frequency + sorted[1].frequency + sorted[2].frequency);
    try t.expectEqual(0, ds.rows.items.len);
    try t.expectEqual(count, reader.rows.scan.rows);
    try t.expect(!budget.exceeded);
    return budget.peak;
}

test "longer spilled WORK scans keep the same peak for the same CLASS cardinality" {
    const small = try measureWork(2049);
    const large = try measureWork(30000);
    try std.testing.expect(small > 0 and small == large);
}

test {
    _ = glm;
    _ = @import("stream_tests.zig");
    _ = @import("stream_glm_tests.zig");
    _ = @import("model_diagnostics_tests.zig");
    _ = @import("model_store_tests.zig");
    _ = @import("model_effects_tests.zig");
    _ = @import("model_population_tests.zig");
    _ = @import("model_rank_tests.zig");
    _ = @import("model_offset_tests.zig");
    _ = @import("stream_inference_tests.zig");
    _ = @import("model_path_tests.zig");
    _ = @import("model_adjustments_tests.zig");
    _ = @import("model_type_iv_tests.zig");
}
