//! Cooperative cancellation. Bind a caller-owned token on the execution
//! thread. Another thread may request cancellation, but never frees storage.
//! The owner unwinds normally and unbinds before retiring the token.
const std = @import("std");
const builtin = @import("builtin");
const diag = @import("../diag.zig");

pub const Point = enum {
    step,
    data,
    scan,
    sort_run,
    sort_worker,
    merge,
    work_flush,
    index_build,
    index_probe,
    output,
    publish,
    model_read,
    model_write,
    model_publish,
};

pub const Token = struct {
    flag: std.atomic.Value(bool) = .init(false),
    // Deterministic injection exists only in test binaries.
    at: if (builtin.is_test) ?Point else void = if (builtin.is_test) null else {},
    skip: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},

    pub fn request(self: *Token) void {
        self.flag.store(true, .monotonic);
    }

    pub fn requested(self: *const Token) bool {
        return self.flag.load(.monotonic);
    }
};

threadlocal var current: ?*Token = null;

pub fn bind(token: ?*Token) ?*Token {
    const previous = current;
    current = token;
    return previous;
}

pub fn pending() bool {
    const token = current orelse return false;
    return token.requested();
}

pub fn check(comptime point: Point) error{QueryCanceled}!void {
    const token = current orelse return;
    if (builtin.is_test and token.at == point) {
        if (token.skip == 0) token.request() else token.skip -= 1;
    }
    if (token.requested()) return error.QueryCanceled;
}

pub fn report(d: *diag.Diagnostics) diag.Error {
    return d.fail(error.ExecError, 0, "Execution cancelled by user.", .{});
}

pub fn checkpoint(comptime point: Point, d: *diag.Diagnostics) diag.Error!void {
    check(point) catch return report(d);
}

test "cancellation belongs to one request and persists until unbound" {
    var first = Token{};
    const saved = bind(&first);
    defer _ = bind(saved);
    first.request();
    try std.testing.expectError(error.QueryCanceled, check(.step));
    var second = Token{};
    const outer = bind(&second);
    try check(.scan);
    _ = bind(outer);
    try std.testing.expectError(error.QueryCanceled, check(.publish));
}
