//! Sequential external records. The reader owns its transport buffer.
//! Only the prefix needed by INPUT survives a refill, even for a record
//! many times larger than the memory budget.
const std = @import("std");
const diag = @import("../diag.zig");

/// Return the trimmed physical length even when only a prefix fits.
fn readRecord(r: *std.Io.Reader, dest: []u8) error{ReadFailed}!?usize {
    var total: usize = 0;
    var trimmed: usize = 0;
    while (true) {
        _ = r.peekByte() catch |err| switch (err) {
            error.EndOfStream => if (total == 0) return null else break,
            error.ReadFailed => return error.ReadFailed,
        };
        const bytes = r.buffered();
        const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
        const chunk = bytes[0..end];
        const keep = @min(dest.len -| total, chunk.len);
        if (keep != 0) @memcpy(dest[total..][0..keep], chunk[0..keep]);
        // Match trimEnd("\r") even when the CRs straddle two refills.
        const content = std.mem.trimEnd(u8, chunk, "\r");
        if (content.len != 0) trimmed = total + content.len;
        total += chunk.len;
        const newline = end < bytes.len;
        r.toss(end + @as(usize, @intFromBool(newline)));
        if (newline) break;
    }
    return trimmed;
}

/// Keeps the File.Reader at a stable address while the cursor borrows
/// its interface. Future transports can supply that interface directly.
pub const File = struct {
    reader: std.Io.File.Reader,
    cursor: Cursor,
    io: std.Io,
    allocator: std.mem.Allocator,

    pub fn open(self: *File, io: std.Io, a: std.mem.Allocator, d: *diag.Diagnostics, path: []const u8, width: usize, skip: usize, take: usize, flowover: bool, depth: usize) diag.Error!void {
        const buf = try a.alloc(u8, 16 * 1024);
        errdefer a.free(buf);
        // Reserve the entire history before opening even a one-shot source.
        // The common one-record path needs no side allocation.
        const bytes = std.math.mul(usize, width, depth) catch
            return d.fail(error.ExecError, 0, "INPUT record window is too large", .{});
        const dest = try a.alloc(u8, bytes);
        errdefer a.free(dest);
        if (depth > 1) _ = std.math.mul(usize, depth, @sizeOf(usize)) catch
            return d.fail(error.ExecError, 0, "INPUT record window is too large", .{});
        const lengths: []usize = if (depth > 1) try a.alloc(usize, depth) else &.{};
        errdefer if (lengths.len > 0) a.free(lengths);
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch
            return d.fail(error.ExecError, 0, "Physical file does not exist, {s}", .{path});
        self.io = io;
        self.allocator = a;
        self.reader = file.reader(io, buf);
        self.cursor = .{
            .reader = &self.reader.interface,
            .dest = dest,
            .width = width,
            .lengths = lengths,
            .path = path,
            .diags = d,
            .skip = skip,
            .take = take,
            .flowover = flowover,
        };
    }

    pub fn close(self: *File) void {
        if (self.cursor.lengths.len > 0) self.allocator.free(self.cursor.lengths);
        self.allocator.free(self.cursor.dest);
        self.allocator.free(self.reader.interface.buffer);
        self.reader.file.close(self.io);
    }
};

pub const Cursor = struct {
    reader: *std.Io.Reader,
    dest: []u8,
    width: usize,
    lengths: []usize,
    // One-based physical ordinals. rows is the furthest read, current is
    // the displayed slot, and origin anchors #n within this INPUT.
    current: usize = 0,
    origin: usize = 0,
    path: []const u8,
    diags: *diag.Diagnostics,
    skip: usize,
    take: usize,
    flowover: bool,
    rows: usize = 0,
    lines: [1][]const u8 = .{""},
    pending_cut: bool = false,
    truncated: bool = false,
    done: bool = false,

    fn read(self: *Cursor, dest: []u8) diag.Error!?usize {
        try @import("cancel.zig").checkpoint(.data, self.diags);
        return readRecord(self.reader, dest) catch
            self.diags.fail(error.ExecError, 0, "I/O error reading INFILE file, {s}", .{self.path});
    }

    /// END= needs just one byte of lookahead. Do not consume or overwrite
    /// the last row until its values have been used by the DATA program.
    pub fn last(self: *Cursor) diag.Error!bool {
        if (self.rows == self.take or self.done) return true;
        _ = self.reader.peekByte() catch |err| switch (err) {
            error.EndOfStream => return true,
            error.ReadFailed => return self.diags.fail(error.ExecError, 0, "I/O error reading INFILE file, {s}", .{self.path}),
        };
        return false;
    }

    pub fn capacity(self: *const Cursor) usize {
        return @max(1, self.lengths.len);
    }

    fn slot(self: *Cursor, ordinal: usize) []u8 {
        const i = (ordinal - 1) % self.capacity();
        return self.dest[i * self.width ..][0..self.width];
    }

    pub fn select(self: *Cursor, ordinal: usize) void {
        std.debug.assert(ordinal > 0 and ordinal <= self.rows and self.rows - ordinal < self.capacity());
        if (self.current == ordinal) return;
        const i = (ordinal - 1) % self.capacity();
        const len = if (self.lengths.len == 0) self.lines[0].len else self.lengths[i];
        self.lines[0] = self.slot(ordinal)[0..len];
        self.current = ordinal;
    }

    /// Before replacing a slot, save only character fields still borrowing
    /// that slot. The caller can revisit other slots without copying them.
    pub fn next(self: *Cursor, pdv: *@import("../pdv.zig").Pdv) diag.Error!bool {
        if (self.done) return false;
        while (self.skip != 0) : (self.skip -= 1) {
            if (try self.read(&.{}) == null) {
                self.done = true;
                return false;
            }
        }
        const target = self.slot(self.rows + 1);
        if (self.rows >= self.capacity() and self.rows != self.take) {
            const start = @intFromPtr(target.ptr);
            for (pdv.vars.items) |*v| {
                if (v.value != .str or v.value.str.len == 0) continue;
                const ptr = @intFromPtr(v.value.str.ptr);
                if (ptr >= start and ptr - start < target.len)
                    v.value.str = try (pdv.value_arena orelse pdv.arena).dupe(u8, v.value.str);
            }
        }
        const len = try self.read(if (self.rows == self.take) &.{} else target) orelse {
            self.done = true;
            return false;
        };
        if (self.rows == self.take) {
            // SAS counts the first record past OBS= for the truncation
            // note only when INPUT actually reaches the limit.
            self.truncated = self.truncated or len > self.width;
            self.done = true;
            return false;
        }
        self.pending_cut = self.pending_cut or len > self.width;
        self.lines[0] = target[0..@min(len, self.width)];
        if (self.lengths.len > 0) self.lengths[self.rows % self.lengths.len] = self.lines[0].len;
        self.rows += 1;
        self.current = self.rows;
        return true;
    }

    pub fn consumed(self: *Cursor) void {
        self.truncated = self.truncated or self.pending_cut;
        self.pending_cut = false;
    }
};

test "readRecord handles CRLF, blanks, truncation and EOF" {
    var r = std.Io.Reader.fixed("ab\r\n\r\nabcdef\r\nxy\r");
    var buf: [4]u8 = undefined;

    const t = std.testing;
    try t.expectEqual(@as(?usize, 2), try readRecord(&r, &buf));
    try t.expectEqualStrings("ab", buf[0..2]);
    try t.expectEqual(@as(?usize, 0), try readRecord(&r, &buf));
    try t.expectEqual(@as(?usize, 6), try readRecord(&r, &buf));
    try t.expectEqualStrings("abcd", &buf);
    try t.expectEqual(@as(?usize, 2), try readRecord(&r, &buf));
    try t.expectEqualStrings("xy", buf[0..2]);
    try t.expectEqual(@as(?usize, null), try readRecord(&r, &buf));
}
