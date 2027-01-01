//! Save a scoring design by name, CLASS membership key and observed tuple.
//! Disk indexes stream in membership order. Save a shared dictionary once
//! even when several interactions reference it. Omit original observations.
const std = @import("std");
const stream = @import("stream.zig");
const Store = stream.ClassStore;
const design = stream.design;
const rows = @import("design_rows.zig");
const Column = @import("../dataset.zig").Column;
const Value = @import("../value.zig").Value;
const ct = @import("../engine/column_table.zig");
const Budget = @import("../engine/budget.zig").Budget;
const join = @import("../engine/join.zig");
const Model = @import("fitted_model.zig").Model;
const wire = @import("model_store.zig");
const format = @import("../format.zig");
const Allocator = std.mem.Allocator;

const snapshot = @import("model_format.zig");

pub fn hasFormats(plan: design.Plan) bool {
    for (plan.classes) |c| if (c.store.dict.bound != null) return true;
    for (plan.interactions) |term| for (term.classes) |c| {
        if (c.store.dict.bound != null) return true;
    };
    return false;
}

fn catalogCheck(spec: []const u8, frozen: bool) !void {
    if (spec.len == 0) return;
    const parsed = format.parseSpec(spec);
    if (parsed.w > 32767 or parsed.d > 32767) return error.InvalidClassFormat;
    // Only an embedded definition can safely override a name collision.
    if (frozen) return;
    for (format.userFormats()) |f| {
        if (std.ascii.eqlIgnoreCase(parsed.name, f.name)) return error.SessionFormat;
    }
}

const LevelOrder = struct {
    levels: []const stream.classes.Level,
    numeric: bool,
    fn before(self: LevelOrder, l: usize, r: usize) bool {
        const x = self.levels[l];
        const y = self.levels[r];
        if (self.numeric) return ct.cmpNumF64(x.value.num, y.value.num) == .lt;
        const cmp = ct.cmpCharBytes(x.label, y.label, false);
        return if (cmp == .eq) x.label.len < y.label.len else cmp == .lt;
    }
};

fn writeStore(out: *wire.Output, s: *Store, portable: bool) !void {
    const fmt = s.dict.column.format orelse "";
    if (s.dict.session_only) return error.SessionFormat;
    try catalogCheck(fmt, s.dict.bound != null);
    try out.count(s.options.column);
    try out.string(fmt);
    try out.flag(s.options.membership.missing == .include);
    try out.flag(s.options.membership.truncate);
    if (portable) try snapshot.write(out, s.dict.bound);
    const numeric = s.dict.raw_numeric;
    try out.count(s.count);
    if (s.resident) |levels| {
        var width: usize = 1;
        if (!numeric) for (levels) |level| {
            width = @max(width, level.label.len);
        };
        try out.count(if (numeric) 0 else width);
        const a = s.budget.allocator();
        const ids = try a.alloc(usize, levels.len);
        defer a.free(ids);
        for (ids, 0..) |*id, i| id.* = i;
        std.mem.sortUnstable(usize, ids, LevelOrder{ .levels = levels, .numeric = numeric }, LevelOrder.before);
        const key = try a.alloc(u8, if (numeric) 8 else width + 8);
        defer a.free(key);
        for (ids) |rank| {
            const level = levels[rank];
            if (numeric) {
                ct.writeF64(key, level.value.num);
            } else {
                ct.writeCharPadded(key[0..width], level.label);
                ct.writeF64(key[width..], @floatFromInt(level.label.len));
            }
            try out.bytes(key);
            try out.count(rank);
        }
        return;
    }
    const index = if (s.ranks) |*r| r else &s.levels.?;
    try out.count(if (numeric) 0 else index.schema[0].width);
    for (0..s.count) |i| {
        const row = try index.row(i);
        try out.bytes(row[0..index.key_bytes]);
        try out.count(if (s.ranks == null) i else @intFromFloat(ct.readF64(row[index.key_bytes..])));
    }
}

fn strictlyOrdered(schema: []const ct.ColSpec, prev: []const u8, key: []const u8) bool {
    var offset: usize = 0;
    for (schema) |col| {
        const cmp = switch (col.kind) {
            .num => ct.cmpNumF64(ct.readF64(prev[offset..]), ct.readF64(key[offset..])),
            .char => ct.cmpCharBytes(prev[offset..][0..col.width], key[offset..][0..col.width], false),
        };
        if (cmp != .eq) return cmp == .lt;
        offset += col.width;
    }
    return false;
}

fn readStore(input: *wire.Input, budget: *Budget, io: std.Io, predictors: []const ?Column, portable: bool) !*Store {
    const a = budget.allocator();
    const slot = try input.index(predictors.len);
    var col = predictors[slot] orelse return error.CorruptStore;
    // Fully validate the descriptor before transferring format ownership.
    const s = try a.create(Store);
    {
        errdefer a.destroy(s);
        const fmt = try input.string(a);
        errdefer a.free(fmt);
        try catalogCheck(fmt, true);
        if (fmt.len != 0) col.format = fmt;
        const membership = stream.classes.Dictionary.Membership{
            .missing = if (try input.flag()) .include else .exclude,
            .truncate = try input.flag(),
        };
        s.* = .{
            .budget = budget,
            .io = io,
            .options = .{ .column = slot, .membership = membership },
            .child = .{ .parent = a, .limit = 0 },
            .dict = stream.classes.Dictionary.init(a, col, membership),
        };
    }
    errdefer s.deinit();
    if (portable) try snapshot.read(input, &s.dict);
    if (s.dict.bound == null) try catalogCheck(col.format orelse "", false);
    s.count = try input.length(16);
    const width = try input.count();
    const numeric = s.dict.raw_numeric;
    if ((width == 0) != numeric or width > 32767 or s.count > input.remaining / (width + 16)) return error.CorruptStore;
    const k: usize = if (numeric) 1 else 2;
    s.rank_schema[0] = if (numeric) ct.ColSpec.num("class") else ct.ColSpec.char("label", width);
    if (!numeric) s.rank_schema[1] = ct.ColSpec.num("length");
    s.rank_schema[k] = ct.ColSpec.num("rank");
    s.ranks = try join.Index.init(budget, io, s.rank_schema[0 .. k + 1], k, s.count);
    const index = &s.ranks.?;
    const raw = try a.alloc(u8, index.spool.width);
    defer a.free(raw);
    const prev = try a.alloc(u8, index.key_bytes);
    defer a.free(prev);
    var seen = try join.Matches.init(budget, io, s.count);
    defer seen.deinit();
    for (0..s.count) |i| {
        const key = raw[0..index.key_bytes];
        try input.bytes(key);
        const v = ct.readF64(key[width..]);
        if (numeric) {
            if (std.math.isInf(v) or (std.math.isNan(v) and s.options.membership.missing == .exclude)) return error.CorruptStore;
        } else {
            if (!(v >= 0 and v <= @as(f64, @floatFromInt(width))) or v != @trunc(v)) return error.CorruptStore;
            for (key[@intFromFloat(v)..width]) |b| if (b != ' ') return error.CorruptStore;
        }
        if (i != 0 and !strictlyOrdered(index.schema[0..k], prev, key)) return error.CorruptStore;
        @memcpy(prev, key);
        const rank = try input.index(s.count);
        if (try seen.contains(rank)) return error.CorruptStore;
        try seen.mark(rank);
        ct.writeF64(raw[index.key_bytes..], @floatFromInt(rank));
        try index.appendRawRow(raw);
    }
    try index.spool.finishWrites();
    return s;
}

const Stores = std.ArrayList(*Store);

fn collect(a: Allocator, list: *Stores, effects: []const design.Effect) !void {
    for (effects) |c| {
        if (std.mem.indexOfScalar(*Store, list.items, c.store) == null) try list.append(a, c.store);
    }
}

fn writeTerms(out: *wire.Output, stores: []const *Store, numeric: []const usize, effects: []const design.Effect) !void {
    try out.count(numeric.len);
    for (numeric) |slot| try out.count(slot);
    try out.count(effects.len);
    for (effects) |c| {
        try out.count(std.mem.indexOfScalar(*Store, stores, c.store).?);
        try out.flag(c.reference != null);
        if (c.reference) |r| try out.count(r);
    }
}

pub fn write(out: *wire.Output, model: *Model, extended: bool, portable: bool) !void {
    const a = model.fit.a;
    const plan = model.encoding.plan;
    try out.count(model.predictors.len);
    for (model.predictors) |column| {
        try out.flag(column != null);
        if (column) |c| {
            try out.string(c.name);
            try out.flag(c.type == .num);
        }
    }
    var stores: Stores = .empty;
    defer stores.deinit(a);
    try collect(a, &stores, plan.classes);
    for (plan.interactions) |term| try collect(a, &stores, term.classes);
    try out.count(stores.items.len);
    for (stores.items) |store| try writeStore(out, store, portable);
    if (extended) {
        try out.flag(plan.offset != null);
        if (plan.offset) |o| {
            try out.flag(o == .exposure);
            try out.count(o.column());
        }
    }
    try out.flag(plan.intercept);
    try writeTerms(out, stores.items, plan.numeric, plan.classes);
    try out.count(plan.interactions.len);
    for (plan.interactions, model.encoding.blocks) |term, *block| {
        try writeTerms(out, stores.items, term.numeric, term.classes);
        if (block.cells) |*idx| {
            try out.count(block.width);
            for (0..block.width) |i| try out.bytes(try idx.row(i));
        }
    }
}

fn readTerms(input: *wire.Input, a: Allocator, stores: []const *Store, predictors: []const ?Column) !design.Interaction {
    const numeric = try a.alloc(usize, try input.length(8));
    for (numeric) |*slot| {
        slot.* = try input.index(predictors.len);
        const col = predictors[slot.*] orelse return error.CorruptStore;
        if (col.type != .num) return error.CorruptStore;
    }
    const effects = try a.alloc(design.Effect, try input.length(9));
    for (effects) |*c| {
        const s = stores[try input.index(stores.len)];
        c.* = .{ .store = s, .reference = if (try input.flag()) try input.index(s.count) else null };
    }
    return .{ .numeric = numeric, .classes = effects };
}

fn readCells(input: *wire.Input, budget: *Budget, io: std.Io, schema: []const ct.ColSpec, classes: []const design.Effect, n: usize) !join.Index {
    const a = budget.allocator();
    var index = try join.Index.init(budget, io, schema, schema.len, n);
    errdefer index.deinit();
    const raw = try a.alloc(u8, index.spool.width);
    defer a.free(raw);
    const prev = try a.alloc(u8, index.spool.width);
    defer a.free(prev);
    for (0..n) |i| {
        try input.bytes(raw);
        for (classes, 0..) |c, j| {
            const rank = ct.readF64(raw[8 * j ..]);
            if (!(rank >= 0 and rank < @as(f64, @floatFromInt(c.width()))) or rank != @trunc(rank)) return error.CorruptStore;
        }
        if (i > 0 and !strictlyOrdered(schema, prev, raw)) return error.CorruptStore;
        @memcpy(prev, raw);
        try index.appendRawRow(raw);
    }
    try index.spool.finishWrites();
    return index;
}

pub fn readModel(input: *wire.Input, budget: *Budget, io: std.Io, fit: design.Fit, extended: bool, portable: bool) !Model {
    const a = budget.allocator();
    var storage = std.heap.ArenaAllocator.init(a);
    errdefer storage.deinit();
    const arena = storage.allocator();
    const predictors = try arena.alloc(?Column, try input.length(1));
    for (predictors) |*column| {
        column.* = if (try input.flag()) .{ .name = try input.string(arena), .type = if (try input.flag()) .num else .char } else null;
        if (column.*) |c| if (c.name.len == 0) return error.CorruptStore;
    }
    const stores = try a.alloc(*Store, try input.length(26));
    defer a.free(stores);
    var built: usize = 0;
    defer for (stores[0..built]) |s| s.deinit();
    for (stores) |*slot| {
        slot.* = try readStore(input, budget, io, predictors, portable);
        built += 1;
    }
    const offset: ?design.Offset = if (extended and try input.flag()) blk: {
        const exposure = try input.flag();
        const i = try input.index(predictors.len);
        const col = predictors[i] orelse return error.CorruptStore;
        if (col.type != .num or (exposure and !fit.family.logLink())) return error.CorruptStore;
        break :blk if (exposure) .{ .exposure = i } else .{ .linear = i };
    } else null;
    const intercept = try input.flag();
    const main = try readTerms(input, arena, stores, predictors);
    var width = try std.math.add(usize, main.numeric.len, @intFromBool(intercept));
    for (main.classes) |c| width = try std.math.add(usize, width, c.width());
    const terms = try arena.alloc(design.Interaction, try input.length(16));
    const blocks = try a.alloc(rows.Block, terms.len);
    errdefer a.free(blocks);
    @memset(blocks, .{ .start = 0, .width = 0 });
    errdefer for (blocks) |*b| if (b.cells) |*idx| idx.deinit();
    // Each block has its own stable schema slice in the model arena.
    var keys: usize = 0;
    for (terms, blocks) |*term, *block| {
        term.* = try readTerms(input, arena, stores, predictors);
        const k = term.classes.len;
        if (term.numeric.len + k < 2) return error.CorruptStore;
        for (term.classes, 0..) |c, j| {
            for (term.classes[0..j]) |prior| if (prior.store.options.column == c.store.options.column) return error.CorruptStore;
        }
        block.start = width;
        block.width = switch (k) {
            0 => 1,
            1 => term.classes[0].width(),
            else => blk: {
                keys = @max(keys, k);
                const schema = try arena.alloc(ct.ColSpec, k);
                @memset(schema, ct.ColSpec.num("rank"));
                const n = try input.length(try std.math.mul(usize, 8, k));
                block.cells = try readCells(input, budget, io, schema, term.classes, n);
                break :blk n;
            },
        };
        width = try std.math.add(usize, width, block.width);
    }
    if (width != fit.beta.len) return error.CorruptStore;
    const capacity = main.numeric.len + @as(usize, @intFromBool(intercept)) + main.classes.len + terms.len;
    const entries = try a.alloc(design.Entry, capacity);
    errdefer a.free(entries);
    const key = try a.alloc(Value, keys);
    for (main.classes) |c| c.store.retain();
    for (terms) |term| for (term.classes) |c| c.store.retain();
    return .{
        .fit = fit,
        .predictors = predictors,
        .storage = storage,
        .schema = &.{},
        .encoding = .{
            .entries = entries,
            .blocks = blocks,
            .key = key,
            .plan = .{ .response = 0, .offset = offset, .numeric = main.numeric, .classes = main.classes, .interactions = terms, .intercept = intercept },
        },
    };
}
