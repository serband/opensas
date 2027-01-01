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
            .staged => |p| p.raw.len / p.width,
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

    /// Build an ordered selection vector. Numeric missings are NaNs with
    /// distinct payloads. Testing four lanes at once preserves all of them.
    fn select(self: Filter, b: *Batch) usize {
        const n = b.data.count;
        const col = switch (self) {
            .all => {
                for (0..n) |i| b.indices[i] = i;
                return n;
            },
            .present => |c| c,
        };
        const kind = b.projection.schema[col].kind;
        var used: usize = 0;
        var i: usize = 0;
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
            const v = b.data.cellBytes(col, i);
            const present = switch (kind) {
                .char => ct.trimTrailingSpaces(v).len != 0,
                .num => !std.math.isNan(ct.readF64(v)),
            };
            if (present) {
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
    rows: usize = 0,
    batches: usize = 0,
    selected: usize = 0,

    /// Leave space for downstream operators, including a writer whose
    /// descriptor may only become available at the first OUTPUT.
    pub fn open(budget: *Budget, source: Source, p: Projection, filter: Filter, max_batch: usize) !Scan {
        const extra = if (source == .work) source.work.work_file.?.width else 0;
        const width = ct.rowByteWidth(p.schema) +| @sizeOf(usize) +| extra;
        const capacity = @min(max_batch, @max(1, source.count() orelse max_batch), (budget.limit - budget.used) / 8 / width);
        if (capacity == 0) return error.MemoryBudgetTooSmall;
        return init(budget.allocator(), source, p, filter, capacity);
    }

    pub fn init(a: std.mem.Allocator, source: Source, p: Projection, filter: Filter, capacity: usize) !Scan {
        if (filter == .present and filter.present >= p.columns.len) return error.SchemaMismatch;
        if (p.columns.len != p.schema.len) return error.SchemaMismatch;
        for (p.columns, p.schema) |idx, c| {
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
                    if (source == .work and (ds.work_file == null or idx >= ds.columns.items.len or
                        (c.kind == .char and ds.columns.items[idx].len != c.width))) return error.SchemaMismatch;
                    if (idx >= ds.columns.items.len or (ds.columns.items[idx].type == .char) != (c.kind == .char)) return error.SchemaMismatch;
                },
            }
        }
        switch (source) {
            inline .native, .xpt => |r| {
                if (std.mem.eql(usize, p.columns, r.proj_cols))
                    r.rewind()
                else
                    try r.setProjection(p.columns);
            },
            .memory, .work, .staged => {},
        }
        var b = try Batch.init(a, p, capacity);
        errdefer b.deinit();
        if (source == .work) b.raw = try a.alloc(u8, try std.math.mul(usize, source.work.work_file.?.width, capacity));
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
            var n = @min(b.data.capacity, (count orelse std.math.maxInt(usize)) - self.rows);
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
            self.rows += n;
            const used = self.filter.select(b);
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
        self.pending = self.pending[1..];
        var off: usize = 0;
        for (self.scan.batch.projection.schema, 0..) |c, i| {
            @memcpy(dst[off..][0..c.width], self.scan.batch.data.cellBytes(i, row));
            off += c.width;
        }
        return true;
    }
};
