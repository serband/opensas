//! Publish a directory member's native file last. Roll back companion
//! changes on a reported I/O error. Separate names cannot provide an
//! instantaneous snapshot to concurrent opens or survive a process crash.
const std = @import("std");
const Io = std.Io;
const cwd = Io.Dir.cwd;

/// File identities for optimistic replacement. Reading the old table is
/// allowed, so access times deliberately do not participate in the check.
const Version = struct {
    path: []const u8,
    stat: Io.File.Stat,

    fn get(io: Io, path: ?[]const u8) !?Version {
        const p = path orelse return null;
        const st = try cwd().statFile(io, p, .{ .follow_symlinks = false });
        if (st.kind != .file) return error.NotRegularFile;
        if (st.permissions.readOnly()) return error.AccessDenied;
        try cwd().access(io, p, .{ .write = true });
        return .{ .path = p, .stat = st };
    }

    fn same(lhs: ?Version, rhs: ?Version) bool {
        const a = lhs orelse return rhs == null;
        const b = rhs orelse return false;
        return std.mem.eql(u8, a.path, b.path) and a.stat.inode == b.stat.inode and
            a.stat.size == b.stat.size and a.stat.mtime.nanoseconds == b.stat.mtime.nanoseconds and
            a.stat.ctime.nanoseconds == b.stat.ctime.nanoseconds and std.meta.eql(a.stat.permissions, b.stat.permissions);
    }
};

pub const Snapshot = struct {
    native: ?Version,
    csv: ?Version,
    labels: ?Version,

    pub fn capture(io: Io, files: *const @import("../io.zig").MemberFiles) !Snapshot {
        if (files.existing(".sas7bndx") != null) return error.IndexedMember;
        if (files.existing(".xpt") != null) return error.TransportMember;
        return .{
            .native = try Version.get(io, files.existing(".sas7bdat")),
            .csv = try Version.get(io, files.existing(".csv")),
            .labels = try Version.get(io, files.existing(@import("../io.zig").label_ext)),
        };
    }

    pub fn matches(self: Snapshot, current: Snapshot) bool {
        return Version.same(self.native, current.native) and Version.same(self.csv, current.csv) and
            Version.same(self.labels, current.labels);
    }
};

pub const Companion = struct {
    path: []const u8,
    existed: bool,
    staged: ?*Io.File.Atomic,
    saved: ?[]const u8 = null,
    installed: bool = false,

    fn install(self: *Companion, arena: std.mem.Allocator, io: Io) !void {
        if (self.existed) {
            const stat = try cwd().statFile(io, self.path, .{ .follow_symlinks = false });
            if (stat.kind != .file) return error.NotRegularFile;
            // Move the old inode rather than copying a potentially large CSV.
            var nonce: u64 = undefined;
            io.random(std.mem.asBytes(&nonce));
            const backup = try std.fmt.allocPrint(arena, "{s}.opensas-{x}", .{ self.path, nonce });
            try cwd().renamePreserve(self.path, cwd(), backup, io);
            self.saved = backup;
        }
        if (self.staged) |file| {
            try file.link(io);
            self.installed = true;
        }
    }

    fn rollback(self: *Companion, io: Io) !void {
        if (self.saved) |old| {
            if (self.installed) {
                try cwd().rename(old, cwd(), self.path, io);
            } else {
                // Do not overwrite a competing file that prevented our link.
                try cwd().renamePreserve(old, cwd(), self.path, io);
            }
        } else if (self.installed) {
            try cwd().deleteFile(io, self.path);
        }
    }
};

fn install(arena: std.mem.Allocator, io: Io, file: *Io.File.Atomic, replace: bool, companions: []Companion) !void {
    for (companions) |*c| try c.install(arena, io);
    if (replace) try file.replace(io) else try file.link(io);
}

/// All writers have finished before this point. Callers still own their
/// temporary files and deinit them on both success and failure.
pub fn publish(arena: std.mem.Allocator, io: Io, file: *Io.File.Atomic, replace: bool, companions: []Companion) !void {
    install(arena, io, file, replace, companions) catch |err| {
        try restore(io, companions);
        return err;
    };
    try cleanup(io, companions);
}

/// For a multi-output step the native files also need undo records.
/// Each member contributes CSV, labels, then native. Keep all old inodes
/// available until the final installation succeeds, even across libraries.
pub fn publishGroup(arena: std.mem.Allocator, io: Io, changes: []Companion) !void {
    for (changes, 0..) |*change, i| {
        if (i % 3 == 0) @import("cancel.zig").check(.publish) catch |err| {
            try restore(io, changes[0..i]);
            return err;
        };
        change.install(arena, io) catch |err| {
            try restore(io, changes[0 .. i + 1]);
            return err;
        };
    }
    try cleanup(io, changes);
}

fn restore(io: Io, companions: []Companion) !void {
    var failed = false;
    var i = companions.len;
    while (i != 0) {
        i -= 1;
        companions[i].rollback(io) catch {
            // Retain a backup if the filesystem also refused restoration.
            failed = true;
        };
    }
    if (failed) return error.CompanionRollbackFailed;
}

fn cleanup(io: Io, companions: []Companion) !void {
    var cleanup_failed = false;
    for (companions) |c| {
        if (c.saved) |old| cwd().deleteFile(io, old) catch {
            cleanup_failed = true;
        };
    }
    if (cleanup_failed) return error.CommittedBackupCleanupFailed;
}
