//! One packed-row interface for permanent SAS files and session WORK.
const std = @import("std");
const native = @import("../sas7bdat.zig");
const Dataset = @import("../dataset.zig").Dataset;
const work = @import("work.zig");
const Snapshot = @import("member_files.zig").Snapshot;
const Budget = @import("budget.zig").Budget;

/// A directory member may need labels and CSV changes alongside its rows.
/// Keep the sealed file private until the caller has staged all of them.
pub const Pending = struct {
    file: ?std.Io.File.Atomic = null,
    expected: Snapshot,
    aliases: []const []const u8,
};

pub const Target = union(enum) {
    native: struct { path: []const u8, pending: ?*Pending = null },
    work: *work.Spool,

    pub fn directory(arena: std.mem.Allocator, path: []const u8, expected: Snapshot, aliases: []const []const u8) !Target {
        const pending = try arena.create(Pending);
        pending.* = .{ .expected = expected, .aliases = aliases };
        return .{ .native = .{ .path = path, .pending = pending } };
    }

    pub fn discardPending(self: Target, io: std.Io) void {
        if (self != .native) return;
        const pending = self.native.pending orelse return;
        if (pending.file) |*file| file.deinit(io);
        pending.file = null;
    }
};

pub const Writer = struct {
    target: Target,
    disk: ?native.StreamWriter = null,
    width: usize,
    rows_written: usize = 0,

    pub fn open(budget: *Budget, io: std.Io, target: Target, ds: *const Dataset) !Writer {
        switch (target) {
            .native => |dest| {
                var w = try native.StreamWriter.prepare(budget.allocator(), ds);
                errdefer w.deinit(io);
                const old = if (dest.pending) |pending| pending.expected.native else null;
                try w.openAtomicPermissions(io, dest.path, if (old) |v| v.stat.permissions else .default_file);
                return .{ .target = target, .width = w.rawRowBytes(), .disk = w };
            },
            .work => |spool| {
                const width = work.rowWidth(ds) orelse return error.SchemaMismatch;
                try spool.init(budget, io, width);
                return .{ .target = target, .width = width };
            },
        }
    }

    /// Pack a typed result into caller-owned scratch reused for each row.
    pub fn writeValues(self: *Writer, ds: *const Dataset, cells: []const @import("../value.zig").Value, scratch: []u8) !void {
        try work.packValues(ds, cells, scratch);
        try self.writeRawRow(scratch);
    }

    pub fn writeRawRow(self: *Writer, raw: []const u8) !void {
        if (raw.len != self.width) return error.SchemaMismatch;
        if (self.disk) |*w| {
            try w.writeRawRow(raw);
        } else {
            @memcpy(try self.target.work.reserve(), raw);
        }
        self.rows_written += 1;
    }

    /// WORK stays staged until its descriptor and rows can be installed
    /// together by the library. The caller owns the spool on every exit.
    pub fn finish(self: *Writer, replace: bool) !void {
        try @import("cancel.zig").check(.output);
        if (self.disk) |*w| {
            if (self.target.native.pending) |pending| {
                if (pending.file != null) return error.Damaged;
                pending.file = try w.seal();
            } else if (replace) try w.finish() else try w.finishNew();
        }
    }

    pub fn deinit(self: *Writer, io: std.Io) void {
        if (self.disk) |*w| w.deinit(io);
    }
};
