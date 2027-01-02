//! Private, fixed-stride WORK storage. Descriptors stay in the Library.
//! A member owns its anonymous file until replacement, deletion or session
//! close. Independent positional reads need no shared seek cursor.
const std = @import("std");
const Budget = @import("budget.zig").Budget;
const BufferPool = @import("buffer_pool.zig").BufferPool;
const Value = @import("../value.zig").Value;
const ct = @import("column_table.zig");
const Pdv = @import("../pdv.zig").Pdv;

pub var trace = false;

pub fn rowWidth(ds: anytype) ?usize {
    var width: usize = 0;
    for (ds.columns.items) |c| {
        const w = if (c.type == .num) 8 else c.len orelse return null;
        if (w == 0) return null;
        width = std.math.add(usize, width, w) catch return null;
    }
    return if (width == 0) null else width;
}

pub fn pack(ds: anytype, pdv: *const Pdv, names: ?[]const []const u8, raw: []u8) !void {
    if (names) |list| if (list.len != ds.columns.items.len) return error.SchemaMismatch;
    return packRow(ds, pdv, names, raw);
}

/// Procedure results already follow the descriptor's column order.
pub fn packValues(ds: anytype, cells: []const Value, raw: []u8) !void {
    if (cells.len != ds.columns.items.len) return error.SchemaMismatch;
    return packRow(ds, cells, null, raw);
}

fn packRow(ds: anytype, source: anytype, names: ?[]const []const u8, raw: []u8) !void {
    var off: usize = 0;
    for (ds.columns.items, 0..) |c, i| {
        const width = if (c.type == .num) 8 else c.len orelse return error.SchemaMismatch;
        if (width == 0 or width > raw.len - off) return error.SchemaMismatch;
        const name = if (names) |list| list[i] else c.name;
        const v = if (@TypeOf(source) == []const Value) source[i] else source.get(name) orelse return error.MissingColumn;
        if (c.type == .num) {
            if (v != .num) return error.TypeMismatch;
            ct.writeF64(raw[off..], Pdv.storedValue(v, c.len).num);
            off += 8;
        } else {
            if (v != .str or v.str.len > width) return error.CharacterOverflow;
            ct.writeCharPadded(raw[off..][0..width], v.str);
            off += width;
        }
    }
    if (off != raw.len) return error.SchemaMismatch;
}

pub fn unpack(ds: anytype, raw: []const u8, cells: []Value) void {
    std.debug.assert(cells.len == ds.columns.items.len);
    unpackPrefix(ds, raw, cells);
}

/// Group reducers return just the packed key columns.
pub fn unpackPrefix(ds: anytype, raw: []const u8, cells: []Value) void {
    var off: usize = 0;
    for (ds.columns.items[0..cells.len], cells) |c, *cell| {
        if (c.type == .num) {
            cell.* = .{ .num = ct.readF64(raw[off..]) };
            off += 8;
        } else {
            const width = c.len.?;
            cell.* = .{ .str = ct.trimTrailingSpaces(raw[off..][0..width]) };
            off += width;
        }
    }
}

pub const File = struct {
    io: std.Io,
    handle: @import("resources.zig").File,
    width: usize,
    rows: usize,
    offsets: []const usize,

    pub fn read(self: File, first: usize, dest: []u8) !void {
        if (dest.len % self.width != 0 or first > self.rows or dest.len / self.width > self.rows - first) return error.Damaged;
        const offset = try std.math.mul(u64, first, self.width);
        if (try self.handle.readPositionalAll(self.io, dest, offset) != dest.len) return error.Damaged;
    }

    pub fn close(self: File) void {
        self.handle.close(self.io);
    }
};

/// Stage rows until the step has succeeded. The first full buffer stays
/// in RAM unless another row arrives. Subsequent buffers reuse its storage.
pub const Spool = struct {
    a: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    buf: []u8 = &.{},
    width: usize = 0,
    used: usize = 0,
    rows: usize = 0,
    file: ?@import("resources.zig").File = null,
    written: u64 = 0,
    failed: bool = false,
    resident_limit: usize = 0,

    pub fn init(self: *Spool, budget: *Budget, io: std.Io, width: usize) !void {
        if (width == 0) return error.SchemaMismatch;
        const available = budget.limit -| budget.used;
        if (width > available) {
            budget.exceeded = true;
            return error.OutOfMemory;
        }
        const allowance = @min(256 * 1024, available / 8);
        const size = @max(1, allowance / width) * width;
        const a = budget.allocator();
        self.* = .{ .a = a, .io = io, .width = width, .buf = try a.alloc(u8, size), .resident_limit = available - size };
    }

    pub fn deinit(self: *Spool) void {
        if (self.file) |f| f.close(self.io);
        if (self.buf.len != 0) self.a.free(self.buf);
        self.* = .{};
    }

    fn flush(self: *Spool) !void {
        if (self.failed) return error.SpillIoError;
        errdefer self.failed = true;
        if (self.used == 0) return;
        if (self.file == null) self.file = try BufferPool.anonymousFile(self.a, self.io);
        self.file.?.writePositionalAll(self.io, self.buf[0..self.used], self.written) catch return error.SpillIoError;
        self.written = try std.math.add(u64, self.written, self.used);
        self.used = 0;
        try @import("cancel.zig").check(.work_flush);
    }

    /// Discard a private scratch run, retaining its file and buffer.
    /// The next spill starts at offset zero. Failed writes stay fatal.
    pub fn resetRows(self: *Spool) void {
        self.rows = 0;
        self.written = 0;
        self.used = 0;
    }

    pub fn reserve(self: *Spool) ![]u8 {
        if (self.failed) return error.SpillIoError;
        if (self.used == self.buf.len) try self.flush();
        const row = self.buf[self.used..][0..self.width];
        self.used += self.width;
        self.rows += 1;
        return row;
    }

    /// Make a disk spool readable without promoting it to a WORK table.
    /// An in-memory spool already holds all its rows in the buffer.
    pub fn finishWrites(self: *Spool) !void {
        if (self.failed) return error.SpillIoError;
        if (self.file != null) try self.flush();
    }

    /// Move ownership only after the final write. An unpublished member
    /// can be discarded by the caller without disturbing the previous one.
    pub fn install(self: *Spool, ds: anytype) !void {
        if (self.failed) return error.SpillIoError;
        if (ds.rowCount() != 0 or rowWidth(ds) != self.width) return error.SchemaMismatch;
        // A packed row of one-byte columns can expand manyfold when
        // materialized as Values. Keep it on disk if the conversion
        // (including the temporary cells) cannot fit alongside the spool.
        if (self.file == null and self.rows != 0) {
            const cells = ds.columns.items.len *| @sizeOf(Value);
            const row = cells +| @sizeOf([]Value) +| self.width;
            if (cells +| row *| self.rows > self.resident_limit) try self.flush();
        }
        if (self.file != null) {
            try self.flush();
            const offsets = try ds.arena.alloc(usize, ds.columns.items.len);
            var offset: usize = 0;
            for (ds.columns.items, offsets) |c, *pos| {
                pos.* = offset;
                offset += if (c.type == .num) 8 else c.len.?;
            }
            ds.work_file = .{ .io = self.io, .handle = self.file.?, .width = self.width, .rows = self.rows, .offsets = offsets };
            self.file = null;
        } else if (self.rows > 0) {
            const cells = try self.a.alloc(Value, ds.columns.items.len);
            defer self.a.free(cells);
            for (0..self.rows) |i| {
                unpack(ds, self.buf[i * self.width ..][0..self.width], cells);
                try ds.appendRow(cells);
            }
        }
    }

    pub fn report(self: *const Spool, name: []const u8) void {
        if (trace) std.debug.print("OPENSAS_WORK member={s} storage={s} rows={d} width={d} written={d}\n", .{
            name, if (self.written == 0) "memory" else "disk", self.rows, self.width, self.written,
        });
    }
};

/// For ordinary generated observations the descriptor is first known at
/// OUTPUT. Decline before accepting anything if the width is not fixed.
pub const Capture = struct {
    io: std.Io,
    budget: Budget,
    spool: Spool = .{},
    declined: bool = false,

    pub fn append(self: *Capture, ds: anytype, pdv: *const Pdv) !bool {
        if (self.declined) return false;
        if (self.spool.width == 0) {
            const width = rowWidth(ds) orelse 0;
            if (width > self.budget.limit) return error.MemoryBudgetTooSmall;
            if (width == 0) {
                self.declined = true;
                return false;
            }
            try self.spool.init(&self.budget, self.io, width);
        }
        // A failed pack can leave half a row in the reserved slot. Abort
        // the entire staged replacement, including earlier spilled buffers.
        errdefer self.spool.deinit();
        try pack(ds, pdv, null, try self.spool.reserve());
        return true;
    }
};

/// Compatibility bridge for interpreter code that expects a complete row
/// list. Stage the list separately so a short read cannot expose a prefix.
pub fn materialize(ds: anytype) !void {
    const file = ds.work_file orelse return;
    const a = ds.backing.?;
    const buf = try a.alloc(u8, @max(1, 65536 / file.width) * file.width);
    defer a.free(buf);
    const cells = try a.alloc(Value, ds.columns.items.len);
    defer a.free(cells);
    var copy = ds.*;
    copy.work_file = null;
    try copy.rows.ensureTotalCapacity(ds.arena, file.rows);
    var first: usize = 0;
    while (first < file.rows) {
        const n = @min(file.rows - first, buf.len / file.width);
        try file.read(first, buf[0 .. n * file.width]);
        for (0..n) |i| {
            unpack(ds, buf[i * file.width ..][0..file.width], cells);
            try copy.appendRow(cells);
        }
        first += n;
    }
    ds.rows = copy.rows;
    ds.work_file = null;
    file.close();
    if (trace) std.debug.print("OPENSAS_WORK member={s} storage=materialized rows={d}\n", .{ ds.name, file.rows });
}

/// Sequential input for a sealed spool. Reuse its write buffer, including
/// when the complete result fits in memory and has no backing file.
pub const SpoolRows = struct {
    spool: *Spool,
    cursor: usize = 0,
    reload: bool = false,

    /// Replay a panel from the first row of its BY group.
    pub fn seek(self: *SpoolRows, row: usize) !void {
        if (row > self.spool.rows) return error.IncompleteRead;
        const cap = self.spool.buf.len / self.spool.width;
        // The current block already contains the previously returned row.
        if (self.cursor == 0 or (self.cursor - 1) / cap != row / cap) self.reload = true;
        self.cursor = row;
    }

    pub fn finishIfExhausted(self: *SpoolRows) !bool {
        return self.cursor == self.spool.rows;
    }

    pub fn nextRawInto(self: *SpoolRows, dst: []u8) !bool {
        if (self.cursor & 255 == 0) try @import("cancel.zig").check(.scan);
        if (try self.finishIfExhausted()) return false;
        const s = self.spool;
        // The disk reader reuses the write buffer. Reading before the
        // last flush would overwrite the unwritten tail with earlier rows.
        if (s.failed) return error.SpillIoError;
        if (s.file != null and s.used != 0) return error.UnfinishedWrite;
        if (dst.len != s.width) return error.SchemaMismatch;
        const capacity = s.buf.len / s.width;
        const offset = self.cursor % capacity * s.width;
        if (s.file) |file| {
            if (offset == 0 or self.reload) {
                const start = self.cursor - self.cursor % capacity;
                const buf = s.buf[0 .. @min(capacity, s.rows - start) * s.width];
                if (try file.readPositionalAll(s.io, buf, start * s.width) != buf.len) return error.IncompleteRead;
                self.reload = false;
            }
        }
        @memcpy(dst, s.buf[offset..][0..s.width]);
        self.cursor += 1;
        return true;
    }
};

test "spilled WORK panels seek across blocks and reuse a shorter run" {
    const t = std.testing;
    var budget = Budget{ .parent = t.allocator, .limit = 64 };
    var spool = Spool{};
    try spool.init(&budget, t.io, 2);
    defer spool.deinit();
    for ([_]u8{ 11, 6 }) |n| {
        spool.resetRows();
        for (0..n) |i| @memset(try spool.reserve(), @intCast(n + i));
        try spool.finishWrites();
        try t.expect(spool.file != null);
        var reader = SpoolRows{ .spool = &spool };
        var row: [2]u8 = undefined;
        for ([_]usize{ n - 1, 1, 0, 4, 2, 3 }) |i| {
            try reader.seek(i);
            try t.expect(try reader.nextRawInto(&row));
            try t.expectEqual(n + i, row[0]);
        }
        try reader.seek(n);
        try t.expect(!try reader.nextRawInto(&row));
        try t.expectError(error.IncompleteRead, reader.seek(n + 1));
    }
}

test "a failed WORK capture discards spilled rows and cannot install a prefix" {
    const t = std.testing;
    const Dataset = @import("../dataset.zig").Dataset;
    const ds = try Dataset.createOwned(t.allocator, "work.stage");
    defer ds.deinit();
    _ = try ds.addColumn("name", .char);
    ds.setLen("name", 4);
    var pdv = Pdv.init(ds.arena);
    try pdv.set("name", .{ .str = "ok" });
    var capture = Capture{ .io = t.io, .budget = .{ .parent = t.allocator, .limit = 64 } };
    defer capture.spool.deinit();
    for (0..3) |_| try t.expect(try capture.append(ds, &pdv));
    try t.expect(capture.spool.file != null);
    try pdv.set("name", .{ .str = "overflow" });
    try t.expectError(error.CharacterOverflow, capture.append(ds, &pdv));
    try t.expectEqual(0, capture.spool.rows);
    try t.expectEqual(0, capture.budget.used);
    try t.expect(capture.spool.file == null);
    try t.expectError(error.SchemaMismatch, capture.spool.install(ds));
    try t.expectEqual(0, ds.rowCount());
}

test "wide WORK rows check packing and stay on disk when cells would exceed the limit" {
    const t = std.testing;
    const Dataset = @import("../dataset.zig").Dataset;
    const ds = try Dataset.createOwned(t.allocator, "many");
    defer ds.deinit();
    for (0..128) |i| {
        const name = try std.fmt.allocPrint(ds.arena, "c{d}", .{i});
        const col = try ds.addColumn(name, .char);
        ds.columns.items[col].len = 1;
    }
    var pdv = Pdv.init(ds.arena);
    for (ds.columns.items) |col| try pdv.set(col.name, .{ .str = "X" });
    var raw: [128]u8 = undefined;
    try t.expectError(error.SchemaMismatch, pack(ds, &pdv, &.{"c0"}, &raw));
    try t.expectError(error.SchemaMismatch, pack(ds, &pdv, null, raw[0..127]));
    try pack(ds, &pdv, null, &raw);
    var budget = Budget{ .parent = t.allocator, .limit = 2048 };
    var spool = Spool{};
    {
        try spool.init(&budget, t.io, raw.len);
        defer spool.deinit();
        @memcpy(try spool.reserve(), &raw);
        try t.expect(spool.file == null);
        try spool.install(ds);
    }
    try t.expect(ds.work_file != null);
    try t.expectEqual(0, budget.used);
    var actual: [128]u8 = undefined;
    try ds.work_file.?.read(0, &actual);
    try t.expectEqualSlices(u8, &raw, &actual);
}

test "generated WORK does not switch to unbounded storage for an oversized first row" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ds = @import("../dataset.zig").Dataset.init(arena.allocator(), "wide");
    _ = try ds.addColumn("s", .char);
    ds.setLen("s", 4096);
    var pdv = Pdv.init(ds.arena);
    try pdv.set("s", .{ .str = "A" });
    var capture = Capture{ .io = t.io, .budget = .{ .parent = t.allocator, .limit = 4095 } };
    defer capture.spool.deinit();
    try t.expectError(error.MemoryBudgetTooSmall, capture.append(&ds, &pdv));
    try t.expect(!capture.declined);
    try t.expectEqual(0, capture.budget.peak);
    capture.budget.limit += 1;
    try t.expect(try capture.append(&ds, &pdv));
    try t.expectEqual(4096, capture.budget.used);
    // No spare bytes for a filename or a second row. Reuse the buffer.
    try t.expect(try capture.append(&ds, &pdv));
    try t.expectEqual(4096, capture.spool.written);
    try t.expectEqual(4096, capture.budget.peak);
}
