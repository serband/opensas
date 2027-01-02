//! Optional counters for one interpreter run. A file has exactly one owner;
//! borrowed handles can read, but only the owner grows or closes the extent.
const std = @import("std");
const dataset = @import("../dataset.zig");

pub var active: ?*Counters = null;

fn length(value: ?[]const u8) usize {
    return if (value) |text| text.len else 0;
}

pub const Counters = struct {
    operator_peak: usize = 0,
    retained_metadata: usize = 0,
    temp_read: u64 = 0,
    temp_written: u64 = 0,
    work_live: u64 = 0,
    work_peak: u64 = 0,

    /// Maximum logical descriptor bytes retained at a step boundary. Exclude
    /// row payloads, allocator slack, parser storage and scratch descriptors.
    pub fn sample(self: *Counters, lib: anytype) void {
        var bytes: usize = 0;
        for ([_][]*dataset.Dataset{ lib.sets.items, lib.step_retired.items, lib.deferred_frees.items }) |sets| {
            for (sets) |ds| {
                bytes +|= @sizeOf(dataset.Dataset) +| ds.name.len +| length(ds.label) +| length(ds.ds_type);
                for (ds.columns.items) |c| {
                    bytes +|= @sizeOf(dataset.Column) +| c.name.len +| length(c.format) +| length(c.informat) +| length(c.label);
                }
                if (ds.sorted_by) |keys| for (keys) |key| {
                    bytes +|= @sizeOf(dataset.SortedKey) +| key.name.len;
                };
                if (ds.work_file) |file| bytes +|= file.offsets.len * @sizeOf(usize);
            }
        }
        self.retained_metadata = @max(self.retained_metadata, bytes);
    }

    pub fn report(self: Counters) void {
        std.debug.print("OPENSAS_RESOURCES operator_peak={d} metadata_peak={d} temp_read={d} temp_written={d} work_peak={d} work_live={d}\n", .{
            self.operator_peak, self.retained_metadata, self.temp_read, self.temp_written, self.work_peak, self.work_live,
        });
    }
};

pub const File = struct {
    raw: std.Io.File,
    extent: u64 = 0,

    pub fn close(self: File, io: std.Io) void {
        self.raw.close(io);
        if (active) |c| c.work_live -= self.extent;
    }

    pub fn readPositionalAll(self: File, io: std.Io, buf: []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
        const c = active orelse return self.raw.readPositionalAll(io, buf, offset);
        var done: usize = 0;
        while (done < buf.len) {
            const n = try self.raw.readPositional(io, &.{buf[done..]}, offset + done);
            if (n == 0) break;
            done += n;
            c.temp_read +|= n;
        }
        return done;
    }

    pub fn writePositionalAll(self: *File, io: std.Io, buf: []const u8, offset: u64) std.Io.File.WritePositionalError!void {
        const c = active orelse return self.raw.writePositionalAll(io, buf, offset);
        var done: usize = 0;
        while (done < buf.len) {
            const n = try self.raw.writePositional(io, &.{buf[done..]}, offset + done);
            if (n == 0) return error.InputOutput;
            done += n;
            c.temp_written +|= n;
            const end = offset + done;
            if (end > self.extent) {
                c.work_live += end - self.extent;
                self.extent = end;
                c.work_peak = @max(c.work_peak, c.work_live);
            }
        }
    }
};
