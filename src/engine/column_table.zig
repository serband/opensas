//! Fixed-stride columnar table backed by `BufferPool`.
//!
//! SAS 9.4 has only two storage types:
//!   - numeric: 8-byte IEEE-754 `f64` (28 special missings ride in NaN payloads)
//!   - character: fixed-length space-padded byte string (`1..32767` bytes)
//!
//! That means every column packs tightly into fixed-size buffer-pool blocks
//! with zero per-cell wrapper objects and zero per-string heap allocations.
//! Both writers and scanners keep at most one pinned block per active column,
//! so sequential processing runs in O(ncols * block_size) RAM regardless of
//! row count.

const std = @import("std");
const Value = @import("../value.zig").Value;
const bp_mod = @import("buffer_pool.zig");
const BufferPool = bp_mod.BufferPool;
const BlockId = bp_mod.BlockId;
const invalid_block = bp_mod.invalid_block;

pub const Error = bp_mod.Error || error{SchemaMismatch};

pub const ColKind = enum { num, char };

pub const ColSpec = struct {
    name: []const u8,
    kind: ColKind,
    /// Byte stride per cell: always 8 for `.num`, `1..32767` for `.char`.
    width: usize,

    pub fn num(name: []const u8) ColSpec {
        return .{ .name = name, .kind = .num, .width = 8 };
    }

    pub fn char(name: []const u8, width: usize) ColSpec {
        return .{ .name = name, .kind = .char, .width = @max(@as(usize, 1), width) };
    }

    pub fn stride(self: ColSpec) usize {
        return if (self.kind == .num) 8 else @max(@as(usize, 1), self.width);
    }
};

/// Compare two SAS numeric values (preserving `._ < . < .A .. .Z < numbers`).
pub fn cmpNumF64(a: f64, b: f64) std.math.Order {
    const am = std.math.isNan(a);
    const bm = std.math.isNan(b);
    if (am and bm) return std.math.order(Value.missingRank(a), Value.missingRank(b));
    if (am) return .lt;
    if (bm) return .gt;
    return std.math.order(a, b);
}

/// Compare two SAS character values with blank-padding semantics and optional
/// ASCII case-folding (`SORTSEQ=LINGUISTIC`).
pub fn cmpCharBytes(a: []const u8, b: []const u8, linguistic: bool) std.math.Order {
    const n = @max(a.len, b.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var ca: u8 = if (i < a.len) a[i] else ' ';
        var cb: u8 = if (i < b.len) b[i] else ' ';
        if (linguistic) {
            ca = std.ascii.toLower(ca);
            cb = std.ascii.toLower(cb);
        }
        if (ca != cb) return std.math.order(ca, cb);
    }
    return .eq;
}

pub inline fn readF64(bytes: []const u8) f64 {
    const bits = std.mem.readInt(u64, bytes[0..8], .little);
    return @bitCast(bits);
}

pub inline fn writeF64(bytes: []u8, x: f64) void {
    const bits: u64 = @bitCast(x);
    std.mem.writeInt(u64, bytes[0..8], bits, .little);
}

pub fn writeCharPadded(dst: []u8, src: []const u8) void {
    const n = @min(dst.len, src.len);
    if (n > 0) @memcpy(dst[0..n], src[0..n]);
    if (n < dst.len) @memset(dst[n..], ' ');
}

pub fn trimTrailingSpaces(src: []const u8) []const u8 {
    return std.mem.trimEnd(u8, src, " ");
}

/// Compute raw fixed-width bytes per row for a schema.
pub fn rowByteWidth(schema: []const ColSpec) error{SchemaMismatch}!usize {
    var total: usize = 0;
    for (schema) |c| {
        if (c.width == 0 or c.width != c.stride()) return error.SchemaMismatch;
        total = std.math.add(usize, total, c.width) catch return error.SchemaMismatch;
    }
    return total;
}

/// Reusable columnar batch for vectorized reads/writes.
pub const DataChunk = struct {
    allocator: std.mem.Allocator,
    capacity: usize,
    count: usize = 0,
    col_data: [][]u8,
    col_strides: []usize,

    /// The two column arrays are fixed costs, even for a one-row batch.
    pub fn descriptorBytes(columns: usize) error{SchemaMismatch}!usize {
        return std.math.mul(usize, columns, @sizeOf([]u8) + @sizeOf(usize)) catch error.SchemaMismatch;
    }

    pub fn init(allocator: std.mem.Allocator, schema: []const ColSpec, capacity: usize) Error!DataChunk {
        _ = try descriptorBytes(schema.len);
        _ = std.math.mul(usize, try rowByteWidth(schema), capacity) catch return error.SchemaMismatch;
        const col_data = try allocator.alloc([]u8, schema.len);
        errdefer allocator.free(col_data);
        const col_strides = try allocator.alloc(usize, schema.len);
        errdefer allocator.free(col_strides);

        var created: usize = 0;
        errdefer {
            for (col_data[0..created]) |buf| allocator.free(buf);
        }
        for (schema, 0..) |c, i| {
            const st = c.stride();
            col_strides[i] = st;
            col_data[i] = try allocator.alloc(u8, st * capacity);
            created += 1;
        }
        return .{
            .allocator = allocator,
            .capacity = capacity,
            .col_data = col_data,
            .col_strides = col_strides,
        };
    }

    pub fn deinit(self: *DataChunk) void {
        for (self.col_data) |buf| self.allocator.free(buf);
        self.allocator.free(self.col_data);
        self.allocator.free(self.col_strides);
    }

    pub fn reset(self: *DataChunk) void {
        self.count = 0;
    }

    pub fn cellBytes(self: *const DataChunk, col: usize, row: usize) []u8 {
        const st = self.col_strides[col];
        return self.col_data[col][row * st .. (row + 1) * st];
    }
};

pub const ColumnTable = struct {
    allocator: std.mem.Allocator,
    pool: *BufferPool,
    schema: []ColSpec,
    /// Number of values packed into one `BufferPool` block per column.
    rows_per_block: []usize,
    /// Per-column list of block IDs holding that column's values.
    col_blocks: []std.ArrayList(BlockId),
    row_count: usize = 0,
    row_bytes: usize = 0,

    pub fn init(allocator: std.mem.Allocator, pool: *BufferPool, schema_in: []const ColSpec) Error!ColumnTable {
        const ncols = schema_in.len;
        const rbytes = try rowByteWidth(schema_in);
        const schema = try allocator.alloc(ColSpec, ncols);
        errdefer allocator.free(schema);
        var names_duped: usize = 0;
        errdefer {
            for (schema[0..names_duped]) |c| allocator.free(c.name);
        }
        const rpb = try allocator.alloc(usize, ncols);
        errdefer allocator.free(rpb);
        const col_blocks = try allocator.alloc(std.ArrayList(BlockId), ncols);
        errdefer allocator.free(col_blocks);

        for (schema_in, 0..) |c, i| {
            const st = c.stride();
            if (st > pool.block_size) return error.OutOfBufferMemory;
            schema[i] = .{
                .name = try allocator.dupe(u8, c.name),
                .kind = c.kind,
                .width = st,
            };
            names_duped += 1;
            rpb[i] = @max(@as(usize, 1), pool.block_size / st);
            col_blocks[i] = .empty;
        }

        return .{
            .allocator = allocator,
            .pool = pool,
            .schema = schema,
            .rows_per_block = rpb,
            .col_blocks = col_blocks,
            .row_bytes = rbytes,
        };
    }

    /// Release all blocks back to the buffer pool and free table metadata.
    pub fn deinit(self: *ColumnTable) void {
        self.discardBlocks();
        for (self.schema) |c| self.allocator.free(c.name);
        self.allocator.free(self.schema);
        self.allocator.free(self.rows_per_block);
        for (self.col_blocks) |*bl| bl.deinit(self.allocator);
        self.allocator.free(self.col_blocks);
    }

    /// Discard every block in the buffer pool (immediately frees RAM/disk slots).
    pub fn discardBlocks(self: *ColumnTable) void {
        for (self.col_blocks) |*bl| {
            for (bl.items) |bid| self.pool.discard(bid);
            bl.clearRetainingCapacity();
        }
        self.row_count = 0;
    }

    pub fn rawByteSize(self: *const ColumnTable) u64 {
        return @as(u64, self.row_count) * @as(u64, self.row_bytes);
    }

    pub fn blockCount(self: *const ColumnTable) usize {
        var total: usize = 0;
        for (self.col_blocks) |bl| total += bl.items.len;
        return total;
    }

    pub fn writer(self: *ColumnTable) Error!TableWriter {
        const ncols = self.schema.len;
        const active_ids = try self.allocator.alloc(BlockId, ncols);
        errdefer self.allocator.free(active_ids);
        const active_ptrs = try self.allocator.alloc(?[]align(8) u8, ncols);
        errdefer self.allocator.free(active_ptrs);
        const active_rows = try self.allocator.alloc(usize, ncols);
        errdefer self.allocator.free(active_rows);

        @memset(active_ids, invalid_block);
        @memset(active_ptrs, null);
        @memset(active_rows, 0);

        return .{
            .table = self,
            .active_ids = active_ids,
            .active_ptrs = active_ptrs,
            .active_rows = active_rows,
        };
    }

    /// Open a streaming sequential scanner. Pass `proj_cols` to read only a
    /// subset of columns (unprojected columns are never pinned or loaded from disk!).
    pub fn scanner(self: *const ColumnTable, allocator: std.mem.Allocator, proj_cols: ?[]const usize) Error!TableScanner {
        const ncols = if (proj_cols) |p| p.len else self.schema.len;
        const cols = try allocator.alloc(usize, ncols);
        errdefer allocator.free(cols);
        if (proj_cols) |p| {
            @memcpy(cols, p);
        } else {
            for (0..ncols) |i| cols[i] = i;
        }

        const block_idx = try allocator.alloc(usize, ncols);
        errdefer allocator.free(block_idx);
        const row_in_block = try allocator.alloc(usize, ncols);
        errdefer allocator.free(row_in_block);
        const pinned_id = try allocator.alloc(BlockId, ncols);
        errdefer allocator.free(pinned_id);
        const pinned_buf = try allocator.alloc(?[]align(8) u8, ncols);
        errdefer allocator.free(pinned_buf);

        @memset(block_idx, 0);
        @memset(row_in_block, 0);
        @memset(pinned_id, invalid_block);
        @memset(pinned_buf, null);

        return .{
            .allocator = allocator,
            .table = self,
            .proj_cols = cols,
            .block_idx = block_idx,
            .row_in_block = row_in_block,
            .pinned_id = pinned_id,
            .pinned_buf = pinned_buf,
            .cur_row = 0,
        };
    }
};

/// Appends rows or raw fixed-stride column values to a `ColumnTable`.
/// Only keeps 1 pinned block per column; full blocks are unpinned immediately
/// so the buffer pool can spill them to disk right away.
pub const TableWriter = struct {
    table: *ColumnTable,
    active_ids: []BlockId,
    active_ptrs: []?[]align(8) u8,
    active_rows: []usize,
    finished: bool = false,

    pub fn appendRow(self: *TableWriter, values: []const Value) Error!void {
        if (values.len != self.table.schema.len) return error.SchemaMismatch;
        // The PDV handles SAS assignment truncation. A storage mismatch
        // must not silently trim a value or advance only some columns.
        for (self.table.schema, values) |col, value| {
            if (col.kind == .char and value == .str and value.str.len > col.width) return error.SchemaMismatch;
        }
        for (self.table.schema, 0..) |col, c| {
            const dst = try self.nextCell(c);
            switch (col.kind) {
                .num => {
                    const x: f64 = switch (values[c]) {
                        .num => |v| v,
                        .str => std.math.nan(f64),
                    };
                    writeF64(dst, x);
                },
                .char => {
                    const s: []const u8 = switch (values[c]) {
                        .str => |v| v,
                        .num => "",
                    };
                    writeCharPadded(dst, s);
                },
            }
        }
        self.table.row_count += 1;
    }

    /// Append a row already packed into contiguous fixed-stride raw column bytes
    /// (zero decoding/re-encoding — used by ExternalSort and HashAgg).
    pub fn appendRawRow(self: *TableWriter, raw_row: []const u8) Error!void {
        if (raw_row.len != self.table.row_bytes) return error.SchemaMismatch;
        var off: usize = 0;
        for (self.table.schema, 0..) |col, c| {
            const st = col.width;
            const dst = try self.nextCell(c);
            @memcpy(dst, raw_row[off .. off + st]);
            off += st;
        }
        self.table.row_count += 1;
    }

    /// Append a row from a slice of per-column raw cell slices.
    pub fn appendRawCells(self: *TableWriter, cells: []const []const u8) Error!void {
        if (cells.len != self.table.schema.len) return error.SchemaMismatch;
        for (self.table.schema, cells) |col, cell| if (cell.len != col.width) return error.SchemaMismatch;
        for (cells, 0..) |cell, c| {
            const dst = try self.nextCell(c);
            @memcpy(dst, cell);
        }
        self.table.row_count += 1;
    }

    /// Unpin every active block and free writer scratch arrays.
    pub fn finish(self: *TableWriter) void {
        if (self.finished) return;
        self.finished = true;
        for (0..self.table.schema.len) |c| {
            if (self.active_ids[c] != invalid_block) {
                self.table.pool.unpin(self.active_ids[c], true);
                self.active_ids[c] = invalid_block;
                self.active_ptrs[c] = null;
            }
        }
        const a = self.table.allocator;
        a.free(self.active_ids);
        a.free(self.active_ptrs);
        a.free(self.active_rows);
    }

    fn nextCell(self: *TableWriter, col: usize) Error![]u8 {
        const rpb = self.table.rows_per_block[col];
        if (self.active_ids[col] != invalid_block and self.active_rows[col] >= rpb) {
            self.table.pool.unpin(self.active_ids[col], true);
            self.active_ids[col] = invalid_block;
            self.active_ptrs[col] = null;
            self.active_rows[col] = 0;
        }
        if (self.active_ids[col] == invalid_block) {
            const bid = try self.table.pool.allocBlock();
            errdefer self.table.pool.discard(bid);
            const buf = self.table.pool.blocks.items[bid].data.?;
            try self.table.col_blocks[col].append(self.table.allocator, bid);
            self.active_ids[col] = bid;
            self.active_ptrs[col] = buf;
            self.active_rows[col] = 0;
        }
        const st = self.table.schema[col].width;
        const r = self.active_rows[col];
        self.active_rows[col] = r + 1;
        return self.active_ptrs[col].?[r * st .. (r + 1) * st];
    }
};

/// Sequential streaming reader over a `ColumnTable`.
/// Keeps at most 1 pinned block per projected column in RAM at a time.
pub const TableScanner = struct {
    allocator: std.mem.Allocator,
    table: *const ColumnTable,
    proj_cols: []usize,
    block_idx: []usize,
    row_in_block: []usize,
    pinned_id: []BlockId,
    pinned_buf: []?[]align(8) u8,
    cur_row: usize,
    closed: bool = false,

    pub fn deinit(self: *TableScanner) void {
        if (self.closed) return;
        self.closed = true;
        for (0..self.proj_cols.len) |i| {
            if (self.pinned_id[i] != invalid_block) {
                self.table.pool.unpin(self.pinned_id[i], false);
                self.pinned_id[i] = invalid_block;
                self.pinned_buf[i] = null;
            }
        }
        self.allocator.free(self.proj_cols);
        self.allocator.free(self.block_idx);
        self.allocator.free(self.row_in_block);
        self.allocator.free(self.pinned_id);
        self.allocator.free(self.pinned_buf);
    }

    /// Decode the next row into `out` (`Value` slice, length == projected columns).
    /// Character slices borrow from the currently pinned block and stay valid
    /// until the next call to `nextRow`, `nextRawInto`, or `deinit`.
    pub fn nextRow(self: *TableScanner, out: []Value) Error!bool {
        if (self.cur_row >= self.table.row_count) return false;
        std.debug.assert(out.len == self.proj_cols.len);
        for (self.proj_cols, 0..) |c, i| {
            const cell = try self.nextCell(i, c);
            out[i] = switch (self.table.schema[c].kind) {
                .num => .{ .num = readF64(cell) },
                .char => .{ .str = trimTrailingSpaces(cell) },
            };
        }
        self.cur_row += 1;
        return true;
    }

    /// Copy the next row's raw fixed-stride bytes into `dst`.
    pub fn nextRawInto(self: *TableScanner, dst: []u8) Error!bool {
        if (self.cur_row >= self.table.row_count) return false;
        var off: usize = 0;
        for (self.proj_cols, 0..) |c, i| {
            const cell = try self.nextCell(i, c);
            @memcpy(dst[off .. off + cell.len], cell);
            off += cell.len;
        }
        self.cur_row += 1;
        return true;
    }

    /// Read up to `chunk.capacity` rows into a reusable `DataChunk`.
    /// Returns the number of rows read (`0` at EOF).
    pub fn nextChunk(self: *TableScanner, chunk: *DataChunk) Error!usize {
        if (self.cur_row >= self.table.row_count) {
            chunk.count = 0;
            return 0;
        }
        const avail = @min(chunk.capacity, self.table.row_count - self.cur_row);
        for (self.proj_cols, 0..) |c, i| {
            const st = self.table.schema[c].width;
            const rpb = self.table.rows_per_block[c];
            var copied: usize = 0;
            while (copied < avail) {
                try self.ensurePinned(i, c);
                const in_blk = rpb - self.row_in_block[i];
                const take = @min(avail - copied, in_blk);
                const src_start = self.row_in_block[i] * st;
                const dst_start = copied * st;
                @memcpy(
                    chunk.col_data[i][dst_start .. dst_start + take * st],
                    self.pinned_buf[i].?[src_start .. src_start + take * st],
                );
                self.row_in_block[i] += take;
                copied += take;
            }
        }
        self.cur_row += avail;
        chunk.count = avail;
        return avail;
    }

    pub fn finishIfExhausted(self: *TableScanner) Error!bool {
        if (self.cur_row < self.table.row_count) return false;
        self.releasePins();
        return true;
    }

    /// Release any pinned blocks between steps without closing the scanner.
    pub fn releasePins(self: *TableScanner) void {
        for (0..self.proj_cols.len) |i| {
            if (self.pinned_id[i] != invalid_block) {
                self.table.pool.unpin(self.pinned_id[i], false);
                self.pinned_id[i] = invalid_block;
                self.pinned_buf[i] = null;
            }
        }
    }

    fn ensurePinned(self: *TableScanner, proj_i: usize, col: usize) Error!void {
        const rpb = self.table.rows_per_block[col];
        if (self.pinned_id[proj_i] != invalid_block and self.row_in_block[proj_i] >= rpb) {
            self.table.pool.unpin(self.pinned_id[proj_i], false);
            self.pinned_id[proj_i] = invalid_block;
            self.pinned_buf[proj_i] = null;
            self.block_idx[proj_i] += 1;
            self.row_in_block[proj_i] = 0;
        }
        if (self.pinned_id[proj_i] == invalid_block) {
            const bid = self.table.col_blocks[col].items[self.block_idx[proj_i]];
            const buf = try self.table.pool.pin(bid);
            self.pinned_id[proj_i] = bid;
            self.pinned_buf[proj_i] = buf;
        }
    }

    fn nextCell(self: *TableScanner, proj_i: usize, col: usize) Error![]u8 {
        try self.ensurePinned(proj_i, col);
        const st = self.table.schema[col].width;
        const r = self.row_in_block[proj_i];
        self.row_in_block[proj_i] = r + 1;
        return self.pinned_buf[proj_i].?[r * st .. (r + 1) * st];
    }
};

test "overflowing row and chunk sizes fail before allocating" {
    const t = std.testing;
    const max = std.math.maxInt(usize);
    try t.expectError(error.SchemaMismatch, rowByteWidth(&.{ ColSpec.char("a", max), ColSpec.num("b") }));
    try t.expectError(error.SchemaMismatch, DataChunk.descriptorBytes(max));
    try t.expectError(error.SchemaMismatch, DataChunk.init(t.allocator, &.{ColSpec.num("x")}, max / 8 + 1));
}

test "a character wider than storage cannot advance part of a row" {
    const t = std.testing;
    var pool = try BufferPool.init(t.allocator, null, null, 65536, 4096);
    defer pool.deinit();
    var table = try ColumnTable.init(t.allocator, &pool, &.{ ColSpec.num("id"), ColSpec.char("s", 2) });
    defer table.deinit();
    var w = try table.writer();
    defer w.finish();
    try t.expectError(error.SchemaMismatch, w.appendRow(&.{ .{ .num = 77 }, .{ .str = "ABC" } }));
    try t.expectError(error.SchemaMismatch, w.appendRawCells(&.{ "12345678", "X" }));
    try t.expectEqual(0, table.row_count);
    try t.expectEqual(0, table.blockCount());
    try w.appendRow(&.{ .{ .num = 42 }, .{ .str = "AB" } });
    try t.expectEqual(1, table.row_count);
}
