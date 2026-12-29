//! Spill-location policy for the out-of-core engine.
//!
//! Order is: the explicitly configured work directory (`--work-dir`), then the
//! platform temporary-directory variables (`TMPDIR`, `TEMP`, `TMP`), then the
//! system temp directory. The process current directory is not used implicitly:
//! it may be a repository, a synced folder, or a network filesystem. Candidate
//! directories must already exist; the engine never creates directories.

const std = @import("std");
const builtin = @import("builtin");

/// CLI main installs the process environment once at startup. Tests and the
/// WASM entry leave it null and use the platform temp fallback.
var process_environ: ?*const std.process.Environ.Map = null;

/// Optional caller-chosen working directory. The CLI exposes this as
/// `--work-dir`; OpenSAS has no on-disk WORK library, so there is no implicit
/// substitute for an explicit choice.
var configured_work_dir: ?[]const u8 = null;

pub fn setWorkDir(path: ?[]const u8) void {
    configured_work_dir = path;
}

pub fn explicitWorkDir() ?[]const u8 {
    const path = configured_work_dir orelse return null;
    return if (path.len > 0) path else null;
}

pub fn setProcessEnvironment(env: ?*const std.process.Environ.Map) void {
    process_environ = env;
}

fn envValue(name: []const u8) ?[]const u8 {
    const map = process_environ orelse return null;
    const value = map.get(name) orelse return null;
    return if (value.len > 0) value else null;
}

fn systemTempDir() []const u8 {
    return if (builtin.os.tag == .windows) "C:\\Windows\\Temp" else "/tmp";
}

pub const Candidates = struct {
    items: [6][]const u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Candidates) []const []const u8 {
        return self.items[0..self.len];
    }

    fn add(self: *Candidates, path: []const u8) void {
        if (path.len == 0 or self.len >= self.items.len) return;
        for (self.items[0..self.len]) |existing| if (std.mem.eql(u8, existing, path)) return;
        self.items[self.len] = path;
        self.len += 1;
    }
};

/// Candidate spill directories in the order agreed for GH#123 PR2.
pub fn candidates() Candidates {
    var out: Candidates = .{};
    if (explicitWorkDir()) |work_dir| out.add(work_dir);
    out.add(envValue("TMPDIR") orelse "");
    out.add(envValue("TEMP") orelse "");
    out.add(envValue("TMP") orelse "");
    out.add(systemTempDir());
    return out;
}

test "spill candidates prefer an explicit work dir, then temp variables and system temp" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const saved = process_environ;
    defer process_environ = saved;

    if (builtin.os.tag == .windows) {
        try env.put("TEMP", "C:\\TempA");
        try env.put("TMP", "C:\\TempB");
    } else {
        try env.put("TMPDIR", "/tmp/opensas-test-tmpdir");
        try env.put("TEMP", "/tmp/opensas-test-temp");
    }
    const saved_work_dir = configured_work_dir;
    defer configured_work_dir = saved_work_dir;
    process_environ = &env;
    configured_work_dir = null;
    const without_work = candidates().slice();
    try std.testing.expect(without_work.len >= 2);
    try std.testing.expect(!std.mem.eql(u8, without_work[0], "."));
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqualStrings("C:\\TempA", without_work[0]);
        try std.testing.expectEqualStrings("C:\\TempB", without_work[1]);
    } else {
        try std.testing.expectEqualStrings("/tmp/opensas-test-tmpdir", without_work[0]);
        try std.testing.expectEqualStrings("/tmp/opensas-test-temp", without_work[1]);
    }

    configured_work_dir = "/work/explicit";
    const got = candidates().slice();
    try std.testing.expectEqualStrings("/work/explicit", got[0]);
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqualStrings("C:\\TempA", got[1]);
        try std.testing.expectEqualStrings("C:\\TempB", got[2]);
    } else {
        try std.testing.expectEqualStrings("/tmp/opensas-test-tmpdir", got[1]);
        try std.testing.expectEqualStrings("/tmp/opensas-test-temp", got[2]);
    }
    try std.testing.expect(std.mem.eql(u8, got[got.len - 1], systemTempDir()));
}
