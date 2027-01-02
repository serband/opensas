//! Native CLI output. The embedded interpreter keeps its caller-owned buffers.
//! Only merged destinations need batch ordering across stdout and stderr.
//! A SQL listing can also stage one complete statement before publication.
const std = @import("std");
const Io = std.Io;
const BufferPool = @import("buffer_pool.zig").BufferPool;
const File = @import("resources.zig").File;

pub const chunk = 16 * 1024;

pub const Channel = struct {
    io: Io,
    dest: Io.File,
    staged: bool,
    buffer: [chunk]u8 = undefined,
    used: usize = 0,
    spill: ?File = null,
    written: u64 = 0,
    failure: ?anyerror = null,

    pub fn deinit(self: *Channel) void {
        if (self.spill) |file| file.close(self.io);
        self.spill = null;
        self.written = 0;
        self.used = 0;
    }

    // A failed write can have delivered a prefix. Never submit it again.
    pub fn write(self: *Channel, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len != 0 and self.failure == null) {
            if (self.used == chunk) self.drain() catch |err| {
                self.failure = err;
                return;
            };
            const n = @min(chunk - self.used, rest.len);
            @memcpy(self.buffer[self.used..][0..n], rest[0..n]);
            self.used += n;
            rest = rest[n..];
        }
    }

    fn drain(self: *Channel) !void {
        const data = self.buffer[0..self.used];
        if (data.len == 0) return;
        if (self.staged) {
            if (self.spill == null) self.spill = try BufferPool.anonymousFile(std.heap.page_allocator, self.io);
            try self.spill.?.writePositionalAll(self.io, data, self.written);
            self.written += data.len;
        } else try self.dest.writeStreamingAll(self.io, data);
        self.used = 0;
    }

    /// A statement must see errors from a direct destination before it
    /// commits its table. Deferred streams retain their batch order.
    pub fn checkpoint(self: *Channel) void {
        if (!self.staged and self.failure == null) self.drain() catch |err| {
            self.failure = err;
        };
    }

    fn transfer(self: *Channel, target: ?*Channel, bytes: []const u8) !void {
        if (target) |other| {
            other.write(bytes);
            if (other.failure) |err| return err;
        } else try self.dest.writeStreamingAll(self.io, bytes);
    }

    fn replay(self: *Channel, target: ?*Channel) !void {
        if (self.spill) |file| {
            var buf: [chunk]u8 = undefined;
            var offset: u64 = 0;
            while (offset < self.written) {
                const data = buf[0..@min(chunk, self.written - offset)];
                if (try file.readPositionalAll(self.io, data, offset) != data.len) return error.IncompleteRead;
                try self.transfer(target, data);
                offset += data.len;
            }
        }
        try self.transfer(target, self.buffer[0..self.used]);
    }

    pub fn publish(self: *Channel, target: ?*Channel) void {
        defer self.deinit();
        if (self.failure == null) self.replay(target) catch |err| {
            self.failure = err;
        };
    }
};

pub const Delivery = struct {
    listing: Channel,
    log: Channel,
    out: *std.ArrayList(u8),
    seed: usize = 0,

    pub fn init(io: Io, out: *std.ArrayList(u8)) Delivery {
        const stdout = Io.File.stdout();
        const stderr = Io.File.stderr();
        const merged = sameDestination(io, stdout, stderr);
        return .{
            .listing = .{ .io = io, .dest = stdout, .staged = merged },
            .log = .{ .io = io, .dest = stderr, .staged = merged },
            .out = out,
        };
    }

    fn sameDestination(io: Io, a: Io.File, b: Io.File) bool {
        const left = a.stat(io) catch return true;
        const right = b.stat(io) catch return true;
        return left.kind == right.kind and left.inode == right.inode;
    }

    // Some ordinary procedures inspect the preceding two bytes to decide
    // whether to insert a blank line. Keep this prefix, but never resend it.
    pub fn drainListing(self: *Delivery) void {
        const bytes = self.out.items;
        if (bytes.len <= self.seed) return;
        self.listing.write(bytes[self.seed..]);
        self.seed = @min(2, bytes.len);
        std.mem.copyForwards(u8, bytes[0..self.seed], bytes[bytes.len - self.seed ..]);
        self.out.shrinkRetainingCapacity(self.seed);
    }

    pub fn failed(self: *const Delivery) bool {
        return self.listing.failure != null or self.log.failure != null;
    }

    // Small PUT logs normally wait for %PUT or final delivery, after any
    // direct format diagnostics. Only a table commit forces a short write.
    pub fn checkpoint(self: *Delivery, committing: bool) error{ExecError}!void {
        self.drainListing();
        self.listing.checkpoint();
        if (committing) self.log.checkpoint();
        if (self.failed()) return error.ExecError;
    }

    pub fn finish(self: *Delivery) void {
        self.drainListing();
        self.listing.publish(null);
        self.log.publish(null);
    }
};

test "staged output replays spilled bytes and the tail once" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "listing", .{ .read = true });
    defer file.close(t.io);
    var c = Channel{ .io = t.io, .dest = file, .staged = true };
    defer c.deinit();
    const block = [_]u8{'a'} ** chunk;
    c.write(&block);
    try t.expect(c.spill == null);
    c.write("end");
    try t.expect(c.spill != null);
    c.checkpoint();
    try t.expectEqual(0, (try file.stat(t.io)).size);
    c.publish(null);
    try t.expect(c.spill == null and c.failure == null);
    c.publish(null);
    var bytes: [chunk + 4]u8 = undefined;
    try t.expectEqual(chunk + 3, try file.readPositionalAll(t.io, &bytes, 0));
    try t.expectEqualSlices(u8, &block, bytes[0..chunk]);
    try t.expectEqualStrings("end", bytes[chunk..][0..3]);
}

test "a failed channel never resubmits a prefix or accepts later writes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "listing", .{});
    defer file.close(t.io);
    var c = Channel{ .io = t.io, .dest = file, .staged = false };
    defer c.deinit();
    c.write("partial");
    c.failure = error.BrokenPipe;
    c.checkpoint();
    c.publish(null);
    c.write("retry");
    c.publish(null);
    try t.expectEqual(0, (try file.stat(t.io)).size);
    try t.expectEqual(error.BrokenPipe, c.failure.?);
}
