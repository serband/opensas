//! A projected scan produces borrowed column batches. A selection is an
//! ordered vector of row indexes, so a filter need not copy surviving cells.
const std = @import("std");
const ct = @import("column_table.zig");
const Dataset = @import("../dataset.zig").Dataset;
const StreamReader = @import("../sas7bdat.zig").StreamReader;

const XportReader = @import("../xport.zig").StreamReader;
const Value = @import("../value.zig").Value;
const Budget = @import("budget.zig").Budget;

pub const Source = union(enum) {
    native: *StreamReader,
    memory: *const Dataset,
    work: *const Dataset,
    xpt: *XportReader,
    // A small, sealed subquery result can be scanned in place without
    // expanding its records into an array of interpreter Values.
    staged: struct { ds: *const Dataset, raw: []const u8, width: usize, offsets: []const usize },

    pub fn count(self: Source) ?usize {
        return switch (self) {
            .native => |r| r.declaredRowCount(),
            .memory, .work => |ds| ds.rowCount(),
            .xpt => null,
            .staged => |p| if (p.width == 0) null else p.raw.len / p.width,
        };
    }
};

/// Bind the file schema once. The same projection drives DATA, SORT and
/// grouping. An XPORT member ends at its padding rather than a row count.
pub fn fileSchema(a: std.mem.Allocator, source: Source, columns: []const usize) ![]ct.ColSpec {
    const schema = try a.alloc(ct.ColSpec, columns.len);
    errdefer a.free(schema);
    switch (source) {
        inline .native, .xpt => |reader| {
            for (columns, schema) |i, *spec| {
                if (i >= reader.sourceColumnCount()) return error.SchemaMismatch;
                const c = reader.sourceColumn(i);
                spec.* = if (c.is_char) ct.ColSpec.char(c.name, c.raw_width) else ct.ColSpec.num(c.name);
            }
        },
        inline .memory, .work, .staged => |src, kind| {
            const ds = if (kind == .staged) src.ds else src;
            for (columns, schema) |i, *spec| {
                if (i >= ds.columns.items.len) return error.SchemaMismatch;
                const c = ds.columns.items[i];
                spec.* = if (c.type == .char) ct.ColSpec.char(c.name, c.len orelse return error.SchemaMismatch) else ct.ColSpec.num(c.name);
            }
        },
    }
    return schema;
}

pub const Projection = struct {
    /// Private eight-byte row reference for reordering existing WORK rows.
    pub const row_id = std.math.maxInt(usize);

    columns: []const usize,
    schema: []const ct.ColSpec,
    // SORT transports the original stored bytes, including NUL padding.
    preserve_padding: bool = false,
};

pub const Filter = union(enum) {
    all,
    present: usize,
    /// Keep only observations where every leading group key is present.
    present_prefix: usize,

    fn hasValue(b: *Batch, col: usize, row: usize) bool {
        const v = b.data.cellBytes(col, row);
        return switch (b.projection.schema[col].kind) {
            .char => ct.trimTrailingSpaces(v).len != 0,
            .num => !std.math.isNan(ct.readF64(v)),
        };
    }

    /// Build an ordered selection vector. Numeric missings are NaNs with
    /// distinct payloads. Testing four lanes at once preserves all of them.
    fn select(self: Filter, b: *Batch, start: usize, n: usize) usize {
        const col = switch (self) {
            .all => {
                for (start..n, 0..) |i, j| b.indices[j] = i;
                return n - start;
            },
            .present_prefix => |width| {
                var kept: usize = 0;
                rows: for (start..n) |row| {
                    for (0..width) |k| if (!hasValue(b, k, row)) continue :rows;
                    b.indices[kept] = row;
                    kept += 1;
                }
                return kept;
            },
            .present => |c| c,
        };
        const kind = b.projection.schema[col].kind;
        var used: usize = 0;
        var i: usize = start;
        if (kind == .num and @import("builtin").cpu.arch.endian() == .little) {
            while (i + 4 <= n) : (i += 4) {
                const vec: @Vector(4, f64) = @bitCast(b.data.col_data[col][i * 8 ..][0..32].*);
                const valid = vec == vec;
                inline for (0..4) |lane| {
                    if (valid[lane]) {
                        b.indices[used] = i + lane;
                        used += 1;
                    }
                }
            }
        }
        while (i < n) : (i += 1) {
            if (hasValue(b, col, i)) {
                b.indices[used] = i;
                used += 1;
            }
        }
        return used;
    }
};

pub const Batch = struct {
    data: ct.DataChunk,
    projection: Projection,
    indices: []usize,
    raw: []u8 = &.{},

    pub fn init(a: std.mem.Allocator, p: Projection, capacity: usize) !Batch {
        if (p.columns.len != p.schema.len or p.columns.len == 0 or capacity == 0) return error.SchemaMismatch;
        const indices = try a.alloc(usize, capacity);
        errdefer a.free(indices);
        return .{ .data = try ct.DataChunk.init(a, p.schema, capacity), .projection = p, .indices = indices };
    }

    pub fn deinit(self: *Batch) void {
        self.data.allocator.free(self.raw);
        self.data.allocator.free(self.indices);
        self.data.deinit();
    }
};

pub const Scan = struct {
    source: Source,
    batch: Batch,
    filter: Filter,
    // Only for inputs without a WHERE predicate. CLASS rejection happens
    // after this range, so even a missing key occupies a position.
    range: @import("../io.zig").ObservationRange = .{},
    rows: usize = 0,
    batches: usize = 0,
    selected: usize = 0,

    /// Prefer one eighth of the available bytes for batch rows. A wide
    /// projection may use more for one row, but never exceed the budget.
    /// The index vector and disk WORK read buffer are in validate's width.
    fn capacityFor(available: usize, columns: usize, width: usize, wanted: usize) !usize {
        const fixed = try ct.DataChunk.descriptorBytes(columns);
        const fits = (available -| fixed) / width;
        const preferred = @max(1, available / 8 / width);
        const capacity = @min(wanted, preferred, fits);
        if (capacity == 0) return error.MemoryBudgetTooSmall;
        return capacity;
    }

    pub fn open(budget: *Budget, source: Source, p: Projection, filter: Filter, max_batch: usize) !Scan {
        const width = try validate(source, p, filter);
        const wanted = @min(max_batch, @max(1, source.count() orelse max_batch));
        const capacity = try capacityFor(budget.limit -| budget.used, p.schema.len, width, wanted);
        return bind(budget.allocator(), source, p, filter, capacity);
    }

    pub fn init(a: std.mem.Allocator, source: Source, p: Projection, filter: Filter, capacity: usize) !Scan {
        const width = try validate(source, p, filter);
        if (capacity == 0 or capacity > std.math.maxInt(usize) / width) return error.SchemaMismatch;
        return bind(a, source, p, filter, capacity);
    }

    // Staged SQL and disk WORK use the same packed record layout. Validate
    // the entire descriptor, even if the projection reads only one field.
    fn packedWidth(ds: *const Dataset, width: usize, offsets: []const usize) !void {
        if (width == 0 or offsets.len != ds.columns.items.len) return error.SchemaMismatch;
        var end: usize = 0;
        for (ds.columns.items, offsets) |c, offset| {
            const len = if (c.type == .num) 8 else c.len orelse return error.SchemaMismatch;
            if (offset != end or len == 0 or len > width - end) return error.SchemaMismatch;
            end += len;
        }
        if (end != width) return error.SchemaMismatch;
    }

    fn validate(source: Source, p: Projection, filter: Filter) !usize {
        var width: usize = @sizeOf(usize);
        switch (source) {
            .memory => |ds| if (ds.work_file != null) return error.SchemaMismatch,
            .work => |ds| {
                const f = ds.work_file orelse return error.SchemaMismatch;
                try packedWidth(ds, f.width, f.offsets);
                width = std.math.add(usize, width, f.width) catch return error.SchemaMismatch;
            },
            .staged => |s| {
                try packedWidth(s.ds, s.width, s.offsets);
                if (s.raw.len % s.width != 0) return error.SchemaMismatch;
            },
            .native, .xpt => {},
        }
        if (filter == .present and filter.present >= p.columns.len) return error.SchemaMismatch;
        if (filter == .present_prefix and (filter.present_prefix == 0 or filter.present_prefix > p.columns.len)) return error.SchemaMismatch;
        if (p.columns.len == 0 or p.columns.len != p.schema.len) return error.SchemaMismatch;
        for (p.columns, p.schema) |idx, c| {
            width = std.math.add(usize, width, c.width) catch return error.SchemaMismatch;
            if (c.width == 0 or (c.kind == .num and c.width != 8)) return error.SchemaMismatch;
            switch (source) {
                inline .native, .xpt => |r| {
                    if (idx >= r.sourceColumnCount()) return error.SchemaMismatch;
                    const col = r.sourceColumn(idx);
                    if (col.is_char != (c.kind == .char) or col.raw_width != c.width) return error.SchemaMismatch;
                },
                inline .memory, .work, .staged => |src, kind| {
                    const ds = if (kind == .staged) src.ds else src;
                    if (source == .memory and idx == Projection.row_id and c.kind == .num) continue;
                    if (idx >= ds.columns.items.len or (ds.columns.items[idx].type == .char) != (c.kind == .char)) return error.SchemaMismatch;
                    if (kind != .memory and c.kind == .char and ds.columns.items[idx].len != c.width) return error.SchemaMismatch;
                },
            }
        }
        return width;
    }

    // Allocate before changing a shared reader. Both setProjection methods
    // commit their own scratch and position together after allocation.
    fn bind(a: std.mem.Allocator, source: Source, p: Projection, filter: Filter, capacity: usize) !Scan {
        var b = try Batch.init(a, p, capacity);
        errdefer b.deinit();
        if (source == .work) b.raw = try a.alloc(u8, try std.math.mul(usize, source.work.work_file.?.width, capacity));
        switch (source) {
            inline .native, .xpt => |r| {
                if (std.mem.eql(usize, p.columns, r.proj_cols))
                    r.rewind()
                else
                    try r.setProjection(p.columns);
            },
            .memory, .work, .staged => {},
        }
        return .{ .source = source, .batch = b, .filter = filter };
    }

    pub fn rewind(self: *Scan) void {
        switch (self.source) {
            inline .native, .xpt => |r| r.rewind(),
            .memory, .work, .staged => {},
        }
        self.rows = 0;
        self.batches = 0;
        self.selected = 0;
    }

    /// Borrowed until the next pull, including the column storage.
    pub fn next(self: *Scan) !?[]const usize {
        const b = &self.batch;
        const p = b.projection;
        const count = self.source.count();
        while (true) {
            try @import("cancel.zig").check(.scan);
            const stop = @min(count orelse std.math.maxInt(usize), self.range.last);
            var n = @min(b.data.capacity, stop - self.rows);
            if (n == 0) return null;
            switch (self.source) {
                inline .native, .xpt => |reader| {
                    for (0..n) |r| {
                        if (!try reader.nextRawRow(reader.row_scratch)) {
                            if (count != null) return error.Damaged;
                            if (r == 0) return null;
                            n = r;
                            break;
                        }
                        var offset: usize = 0;
                        for (p.schema, 0..) |c, j| {
                            const src = reader.row_scratch[offset..][0..c.width];
                            const dst = b.data.cellBytes(j, r);
                            // Match the native SAS reader on NUL-padded text.
                            if (c.kind == .char and !p.preserve_padding) {
                                ct.writeCharPadded(dst, std.mem.trimEnd(u8, src, " \x00"));
                            } else @memcpy(dst, src);
                            offset += c.width;
                        }
                    }
                },
                .staged => |src| {
                    for (p.columns, p.schema, 0..) |col, spec, j| {
                        for (0..n) |r| {
                            const offset = (self.rows + r) * src.width + src.offsets[col];
                            @memcpy(b.data.cellBytes(j, r), src.raw[offset..][0..spec.width]);
                        }
                    }
                },
                .work => |ds| {
                    const file = ds.work_file.?;
                    try file.read(self.rows, b.raw[0 .. n * file.width]);
                    for (p.columns, p.schema, 0..) |col, spec, j| {
                        const offset = file.offsets[col];
                        for (0..n) |r| {
                            const src = b.raw[r * file.width + offset ..][0..spec.width];
                            @memcpy(b.data.cellBytes(j, r), src);
                        }
                    }
                },
                .memory => |ds| {
                    for (p.columns, 0..) |col, j| {
                        for (0..n) |r| {
                            const dst = b.data.cellBytes(j, r);
                            if (col == Projection.row_id) {
                                std.mem.writeInt(u64, dst[0..8], self.rows + r, .little);
                                continue;
                            }
                            switch (ds.rows.items[self.rows + r][col]) {
                                .num => |x| {
                                    if (p.schema[j].kind != .num) return error.SchemaMismatch;
                                    ct.writeF64(dst, x);
                                },
                                .str => |s| {
                                    if (p.schema[j].kind != .char or s.len > dst.len) return error.SchemaMismatch;
                                    ct.writeCharPadded(dst, s);
                                },
                            }
                        }
                    }
                },
            }
            b.data.count = n;
            self.batches += 1;
            const base = self.rows;
            self.rows += n;
            const span = self.range.bounds(self.rows);
            const used = self.filter.select(b, span.lo -| base, span.hi -| base);
            self.selected += used;
            if (used > 0) return b.indices[0..used];
        }
    }
};

/// Adapt a batch pipeline to an operator that consumes packed rows, such
/// as the shared stable external sort. Selected rows keep their input order.
pub const Rows = struct {
    scan: *Scan,
    pending: []const usize = &.{},

    pub fn rewind(self: *Rows) void {
        self.scan.rewind();
        self.pending = &.{};
    }

    pub fn finishIfExhausted(self: *Rows) !bool {
        if (self.pending.len == 0) self.pending = try self.scan.next() orelse return true;
        return false;
    }

    /// Borrow the current record until the next pull. State that survives a
    /// SET must be copied by the executor before the batch can be refilled.
    pub fn nextValues(self: *Rows, cells: []Value) !bool {
        return try self.nextNumbered(cells) != null;
    }

    /// One-based position before scan filtering, even if whole batches
    /// were skipped. The selection contains offsets in the current batch.
    pub fn nextNumbered(self: *Rows, cells: []Value) !?usize {
        if (try self.finishIfExhausted()) return null;
        const row = self.pending[0];
        self.pending = self.pending[1..];
        const schema = self.scan.batch.projection.schema;
        if (schema.len != cells.len) return error.SchemaMismatch;
        for (schema, cells, 0..) |spec, *cell, i| {
            const bytes = self.scan.batch.data.cellBytes(i, row);
            cell.* = switch (spec.kind) {
                .num => .{ .num = ct.readF64(bytes) },
                .char => .{ .str = ct.trimTrailingSpaces(bytes) },
            };
        }
        return self.scan.rows - self.scan.batch.data.count + row + 1;
    }

    pub fn nextRawInto(self: *Rows, dst: []u8) !bool {
        if (try self.finishIfExhausted()) return false;
        const row = self.pending[0];
        var off: usize = 0;
        for (self.scan.batch.projection.schema, 0..) |c, i| {
            if (c.width > dst.len - off) return error.SchemaMismatch;
            @memcpy(dst[off..][0..c.width], self.scan.batch.data.cellBytes(i, row));
            off += c.width;
        }
        self.pending = self.pending[1..];
        return true;
    }
};

test "engine resource admission rejects malformed memory, WORK and staged projections before allocation" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ds = Dataset.init(arena.allocator(), "src");
    _ = try ds.addColumn("x", .num);
    _ = try ds.addColumn("c", .char);
    ds.setLen("c", 2);
    const p = Projection{ .columns = &.{0}, .schema = &.{ct.ColSpec.num("x")} };
    const bad = Projection{ .columns = &.{2}, .schema = p.schema };
    var budget = Budget{ .parent = t.allocator, .limit = 4096 };
    const raw = [_]u8{0} ** 10;
    var staged = Source{ .staged = .{ .ds = &ds, .raw = &raw, .width = 10, .offsets = &.{ 0, 8 } } };
    for ([_]Source{ .{ .memory = &ds }, staged }) |source| {
        try t.expectError(error.SchemaMismatch, Scan.open(&budget, source, bad, .all, 8));
        try t.expectError(error.SchemaMismatch, Scan.open(&budget, source, p, .{ .present = 1 }, 8));
        try t.expectError(error.SchemaMismatch, Scan.open(&budget, source, p, .{ .present_prefix = 2 }, 8));
        try t.expectError(error.SchemaMismatch, Scan.init(t.allocator, source, p, .all, std.math.maxInt(usize)));
    }
    try t.expectError(error.SchemaMismatch, Scan.open(&budget, .{ .work = &ds }, p, .all, 8));
    try t.expectError(error.SchemaMismatch, Scan.open(&budget, staged, .{ .columns = &.{1}, .schema = &.{ct.ColSpec.char("c", 3)} }, .all, 8));
    for ([_][]const usize{ &.{0}, &.{ 0, 9 }, &.{ 0, std.math.maxInt(usize) } }) |offsets| {
        staged.staged.offsets = offsets;
        try t.expectError(error.SchemaMismatch, Scan.open(&budget, staged, p, .all, 8));
    }
    staged.staged.offsets = &.{ 0, 8 };
    staged.staged.raw = raw[0..9];
    try t.expectError(error.SchemaMismatch, Scan.open(&budget, staged, p, .all, 8));
    staged.staged.width = 0;
    try t.expectError(error.SchemaMismatch, Scan.open(&budget, staged, p, .all, 8));
    try t.expectEqual(0, budget.peak);
}

test "engine resource admission keeps native and XPORT readers positioned after refusal or failed allocation" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ds = Dataset.init(a, "src");
    _ = try ds.addColumn("x", .num);
    _ = try ds.addColumn("y", .num);
    for ([_]f64{ 11, 22 }) |x| try ds.appendRow(&.{ .{ .num = x }, .{ .num = x + 1 } });
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ @import("../sas7bdat.zig"), @import("../xport.zig") }, 0..) |format, i| {
        const file = if (i == 0) "src.sas7bdat" else "src.xpt";
        try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = try format.write(a, &ds) });
        var r = try format.StreamReader.open(t.allocator, t.io, try tmp.dir.realPathFileAlloc(t.io, file, a), "src");
        defer r.deinit();
        const source = if (i == 0) Source{ .native = &r } else Source{ .xpt = &r };
        var row: [2]Value = undefined;
        try t.expect(try r.nextRow(&row));
        try t.expectEqual(11, row[0].num);
        var budget = Budget{ .parent = t.allocator, .limit = 1 };
        const p = Projection{ .columns = &.{1}, .schema = &.{ct.ColSpec.num("y")} };
        try t.expectError(error.SchemaMismatch, Scan.open(&budget, source, .{ .columns = &.{2}, .schema = p.schema }, .all, 1));
        try t.expectError(error.MemoryBudgetTooSmall, Scan.open(&budget, source, p, .all, 1));
        try t.expectError(error.OutOfMemory, Scan.init(budget.allocator(), source, p, .all, 1));
        try t.expectEqualSlices(usize, &.{ 0, 1 }, r.proj_cols);
        try t.expect(try r.nextRow(&row));
        try t.expectEqual(22, row[0].num);
        budget.limit = 4096;
        var scan = try Scan.open(&budget, source, p, .all, 1);
        defer scan.batch.deinit();
        try t.expectEqual(1, (try scan.next()).?.len);
        try t.expectEqual(12, ct.readF64(scan.batch.data.cellBytes(0, 0)));
    }
}

test "wide scan fits one maximum-length cell and refuses the first byte beyond its budget" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ds = Dataset.init(arena.allocator(), "wide");
    _ = try ds.addColumn("s", .char);
    ds.setLen("s", 32767);
    const value = "A" ** 32766 ++ "Z";
    try ds.appendRow(&.{.{ .str = value }});
    try ds.appendRow(&.{.{ .str = " " }});
    const p = Projection{ .columns = &.{0}, .schema = &.{ct.ColSpec.char("s", value.len)} };
    const required = value.len + @sizeOf(usize) + @sizeOf([]u8) + @sizeOf(usize);
    var budget = Budget{ .parent = t.allocator, .limit = required - 1 };
    try t.expectError(error.MemoryBudgetTooSmall, Scan.open(&budget, .{ .memory = &ds }, p, .all, 1024));
    try t.expectEqual(0, budget.peak);
    budget.limit = required;
    {
        var scan = try Scan.open(&budget, .{ .memory = &ds }, p, .all, 1024);
        defer scan.batch.deinit();
        try t.expectEqual(1, scan.batch.data.capacity);
        try t.expectEqual(required, budget.used);
        var cells: [1]Value = undefined;
        var rows = Rows{ .scan = &scan };
        var short: [8]u8 = undefined;
        try t.expectError(error.SchemaMismatch, rows.nextRawInto(&short));
        try t.expect(try rows.nextValues(&cells));
        try t.expectEqualStrings(value, cells[0].str);
        try t.expect(try rows.nextValues(&cells));
        try t.expectEqual(0, cells[0].str.len);
        try t.expect(!try rows.nextValues(&cells));
    }
    try t.expectEqual(0, budget.used);
}

test "wide scan counts every descriptor and rejects column 257 before allocating" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ds = Dataset.init(arena.allocator(), "many");
    var columns: [257]usize = undefined;
    var schema: [257]ct.ColSpec = undefined;
    const values = [_]Value{.{ .str = "A" }} ** 257;
    for (&columns, &schema, 0..) |*col, *spec, i| {
        const name = try std.fmt.allocPrint(arena.allocator(), "v{d}", .{i});
        col.* = try ds.addColumn(name, .char);
        ds.columns.items[i].len = 128;
        spec.* = ct.ColSpec.char(name, 128);
    }
    try ds.appendRow(&values);
    const per_column = 128 + @sizeOf([]u8) + @sizeOf(usize);
    var budget = Budget{ .parent = t.allocator, .limit = 256 * per_column + @sizeOf(usize) };
    const source = Source{ .memory = &ds };
    const all = Projection{ .columns = &columns, .schema = &schema };
    try t.expectError(error.MemoryBudgetTooSmall, Scan.open(&budget, source, all, .all, 1024));
    try t.expectEqual(0, budget.peak);
    {
        var scan = try Scan.open(&budget, source, .{ .columns = columns[0..256], .schema = schema[0..256] }, .all, 1024);
        defer scan.batch.deinit();
        try t.expectEqual(budget.limit, budget.used);
        try t.expectEqual(1, (try scan.next()).?.len);
        try t.expectEqualStrings("A", ct.trimTrailingSpaces(scan.batch.data.cellBytes(255, 0)));
    }
    try t.expectEqual(0, budget.used);
    budget.limit += per_column;
    var retry = try Scan.open(&budget, source, all, .all, 1);
    defer retry.batch.deinit();
    try t.expectEqual(budget.limit, budget.used);
    try t.expectEqual(1, (try retry.next()).?.len);
}

test "input limits precede missing CLASS exclusion and survive a replay" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ds = Dataset.init(arena.allocator(), "groups");
    _ = try ds.addColumn("g", .num);
    for ([_]f64{ 1, 2, 3, std.math.nan(f64), 5, 6, 7, 8, 9 }) |g|
        try ds.appendRow(&.{.{ .num = g }});
    const p = Projection{ .columns = &.{0}, .schema = &.{ct.ColSpec.num("g")} };
    var scan = try Scan.init(t.allocator, .{ .memory = &ds }, p, .{ .present = 0 }, 2);
    defer scan.batch.deinit();
    scan.range = .{ .first = 4, .last = 7 };
    for (0..2) |_| {
        var rows = Rows{ .scan = &scan };
        var cells: [1]Value = undefined;
        for (5..8) |n| try t.expectEqual(n, (try rows.nextNumbered(&cells)).?);
        try t.expectEqual(null, try rows.nextNumbered(&cells));
        try t.expectEqual(7, scan.rows);
        scan.rewind();
    }
    scan.range = .{ .last = 0 };
    try t.expectEqual(null, try scan.next());
    try t.expectEqual(0, scan.batches);
    try t.expectEqual(0, scan.selected);
}
