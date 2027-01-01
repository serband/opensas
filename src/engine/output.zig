//! One packed-row interface for permanent SAS files and session WORK.
const std = @import("std");
const native = @import("../sas7bdat.zig");
const Dataset = @import("../dataset.zig").Dataset;
const work = @import("work.zig");
const Budget = @import("budget.zig").Budget;

pub const Target = union(enum) {
    native: []const u8,
    work: *work.Spool,
};

pub const Writer = struct {
    target: Target,
    disk: ?native.StreamWriter = null,
    width: usize,
    rows_written: usize = 0,

    pub fn open(budget: *Budget, io: std.Io, target: Target, ds: *const Dataset) !Writer {
        switch (target) {
            .native => |path| {
                var w = try native.StreamWriter.prepare(budget.allocator(), ds);
                errdefer w.deinit(io);
                try w.openAtomic(io, path);
                return .{ .target = target, .width = w.rawRowBytes(), .disk = w };
            },
            .work => |spool| {
                const width = work.rowWidth(ds) orelse return error.SchemaMismatch;
                try spool.init(budget, io, width);
                return .{ .target = target, .width = width };
            },
        }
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
        if (self.disk) |*w| {
            if (replace) try w.finish() else try w.finishNew();
        }
    }

    pub fn deinit(self: *Writer, io: std.Io) void {
        if (self.disk) |*w| w.deinit(io);
    }
};
