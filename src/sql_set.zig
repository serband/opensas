//! A compound SELECT combines two sealed projections. Concatenation
//! reads them in order. Other operators sort the aligned rows once and
//! keep just two multiplicities for the current value.
const std = @import("std");
const sas = @import("sas");
const ct = sas.engine.column_table;
const work = sas.engine.work;
const Dataset = sas.dataset.Dataset;
const Select = sas.sql.StreamSelect;
const Key = sas.engine.external_sort.SortKey;
const Writer = @import("sql_plan.zig").Writer;
const Metrics = @import("sql_plan.zig").Metrics;
const Mapping = [2]?usize;

pub const Set = struct {
    op: Select.Operation,
    inputs: [2]*Dataset,
    out: *Dataset,
    map: []const Mapping,
    keys: []const Key,
    schema: []const ct.ColSpec,

    fn stack(op: Select.Operation) bool {
        return op.kind == .outer_union or (op.kind == .union_ and op.all);
    }

    pub fn bind(a: std.mem.Allocator, req: Select, inputs: [2]*Dataset) !Set {
        const op = req.compound.?.op;
        const out = try a.create(Dataset);
        out.* = Dataset.init(a, req.output);
        const left = inputs[0].columns.items;
        const right = inputs[1].columns.items;
        var map: std.ArrayList(Mapping) = .empty;
        for (left, 0..) |c, i| {
            const j = if (op.corr) inputs[1].indexOf(c.name) else if (op.kind != .outer_union and i < right.len) i else null;
            if (j == null and op.corr and op.kind != .outer_union) continue;
            try map.append(a, .{ i, j });
        }
        for (right, 0..) |c, j| {
            if (op.corr) {
                if (op.kind != .outer_union or inputs[0].indexOf(c.name) != null) continue;
            } else if (op.kind != .outer_union and j < left.len) continue;
            try map.append(a, .{ null, j });
        }
        if (map.items.len == 0) return error.Ineligible;
        const schema = try a.alloc(ct.ColSpec, map.items.len + @as(usize, @intFromBool(!stack(op))));
        for (map.items, 0..) |pair, pos| {
            var c = if (pair[0]) |i| left[i] else right[pair[1].?];
            if (pair[1]) |j| {
                if (c.type != right[j].type) return error.Ineligible;
                if (c.type == .char) c.len = @max(c.len orelse return error.Ineligible, right[j].len orelse return error.Ineligible);
            }
            if (out.indexOf(c.name) != null) return error.Ineligible;
            _ = try out.addColumnLike(c.name, c);
            schema[pos] = if (c.type == .num) ct.ColSpec.num(c.name) else ct.ColSpec.char(c.name, c.len orelse return error.Ineligible);
        }
        var keys: std.ArrayList(Key) = .empty;
        for (req.q.order) |term| {
            if (term.expr_toks != null or term.case_toks != null) return error.Ineligible;
            const col = term.idx orelse out.indexOf(term.col) orelse return error.Ineligible;
            if (col >= map.items.len) return error.Ineligible;
            try keys.append(a, .{ .col = col, .desc = term.desc });
        }
        if (!stack(op)) {
            // Append every remaining visible field to break ties. The
            // final byte identifies the input and is never a sort key.
            for (0..map.items.len) |i| {
                for (keys.items) |k| {
                    if (k.col == i) break;
                } else try keys.append(a, .{ .col = i });
            }
            schema[map.items.len] = ct.ColSpec.char("", 1);
        }
        return .{ .op = op, .inputs = inputs, .out = out, .map = map.items, .keys = keys.items, .schema = schema };
    }

    pub fn execute(self: *const Set, budget: *sas.engine.Budget, io: std.Io, spools: [2]*work.Spool, target: sas.engine.output.Target) !Metrics {
        var out = try sas.engine.output.Writer.open(budget, io, target, self.out);
        defer out.deinit(io);
        var writer = Writer{ .file = &out, .width = out.width };
        const stats = try self.combine(budget, io, spools, &writer);
        try out.finish(false);
        return stats;
    }

    pub fn combine(self: *const Set, budget: *sas.engine.Budget, io: std.Io, spools: [2]*work.Spool, file: *Writer) !Metrics {
        const a = budget.allocator();
        const raw = try a.alloc(u8, @max(spools[0].width, spools[1].width));
        defer a.free(raw);
        const cells = try a.alloc(sas.Value, @max(self.inputs[0].columns.items.len, self.inputs[1].columns.items.len));
        defer a.free(cells);
        var reader = Reader{ .set = self, .raw = raw, .cells = cells, .streams = .{ .{ .spool = spools[0] }, .{ .spool = spools[1] } } };
        const saved = try a.alloc(u8, file.width);
        defer a.free(saved);
        var sink = Fold{ .set = self, .writer = file, .saved = saved };
        var stats = Metrics{ .rows = try std.math.add(usize, spools[0].rows, spools[1].rows) };
        if (self.keys.len == 0) {
            while (try reader.nextRawInto(saved)) try file.writeRawRow(saved);
        } else {
            const result = try sas.engine.order.executeRows(budget, io, self.schema, stats.rows, &reader, &sink, .{ .keys = self.keys });
            if (result.stats.rows_in != stats.rows) return error.IncompleteRead;
            stats.record(result);
            try sink.flush();
        }
        if (!try reader.finishIfExhausted()) return error.IncompleteRead;
        stats.output = file.rows_written;
        return stats;
    }
};

const Reader = struct {
    set: *const Set,
    streams: [2]work.SpoolRows,
    raw: []u8,
    cells: []sas.Value,
    arm: usize = 0,

    pub fn finishIfExhausted(self: *Reader) !bool {
        while (self.arm < 2 and try self.streams[self.arm].finishIfExhausted()) self.arm += 1;
        return self.arm == 2;
    }

    pub fn nextRawInto(self: *Reader, row: []u8) !bool {
        if (try self.finishIfExhausted()) return false;
        const stream = &self.streams[self.arm];
        const raw = self.raw[0..stream.spool.width];
        if (!try stream.nextRawInto(raw)) return error.IncompleteRead;
        const ds = self.set.inputs[self.arm];
        work.unpack(ds, raw, self.cells[0..ds.columns.items.len]);
        var pos: usize = 0;
        for (self.set.map, self.set.out.columns.items) |pair, c| {
            const src = pair[self.arm];
            if (c.type == .num) {
                ct.writeF64(row[pos..], if (src) |i| self.cells[i].num else sas.Value.missing.num);
                pos += 8;
            } else {
                ct.writeCharPadded(row[pos..][0..c.len.?], if (src) |i| self.cells[i].str else "");
                pos += c.len.?;
            }
        }
        if (!Set.stack(self.set.op)) row[pos] = @intCast(self.arm);
        return true;
    }
};

const Fold = struct {
    set: *const Set,
    writer: *Writer,
    saved: []u8,
    counts: [2]usize = .{ 0, 0 },

    fn flush(self: *Fold) !void {
        const l = self.counts[0];
        const r = self.counts[1];
        const n: usize = switch (self.set.op.kind) {
            .union_ => @intFromBool(l + r != 0),
            .intersect => if (self.set.op.all) @min(l, r) else @intFromBool(l != 0 and r != 0),
            .except => if (self.set.op.all) l -| r else @intFromBool(l != 0 and r == 0),
            .outer_union => 0,
        };
        for (0..n) |_| try self.writer.writeRawRow(self.saved);
        self.counts = .{ 0, 0 };
    }

    pub fn appendRawRow(self: *Fold, row: []const u8) !void {
        if (Set.stack(self.set.op)) return self.writer.writeRawRow(row);
        const fields = self.set.schema[0..self.set.map.len];
        if (self.counts[0] + self.counts[1] == 0 or !@import("sql_group.zig").sameKey(fields, self.saved, row)) {
            try self.flush();
            @memcpy(self.saved, row[0..self.saved.len]);
        }
        self.counts[row[self.saved.len]] += 1;
    }
};
