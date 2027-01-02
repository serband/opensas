//! Account live allocation requests across an execution plan. Child budgets
//! can reserve space for an operator while still charging the parent.
//! Based on the bounded allocator in the original hash aggregation prototype.
const std = @import("std");

pub const Budget = struct {
    parent: std.mem.Allocator,
    limit: usize,
    used: usize = 0,
    peak: usize = 0,
    exceeded: bool = false,

    pub fn allocator(self: *Budget) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    fn updatePeak(self: *Budget) void {
        if (self.used <= self.peak) return;
        self.peak = self.used;
        if (@import("resources.zig").active) |c| c.operator_peak = @max(c.operator_peak, self.peak);
    }

    fn parentBudget(self: *Budget) ?*Budget {
        if (self.parent.vtable != self.allocator().vtable) return null;
        return @ptrCast(@alignCast(self.parent.ptr));
    }

    /// Charge memory supplied outside the allocator, e.g. a native thread
    /// stack. Only the coordinator touches budgets. A declined optional
    /// reservation leaves all ancestors usable, including the spill margin.
    pub fn reserveExternal(self: *Budget, bytes: usize, margin: usize) bool {
        const available = self.limit - self.used;
        if (bytes > available or margin > available - bytes) return false;
        if (self.parentBudget()) |p| if (!p.reserveExternal(bytes, margin)) return false;
        self.used += bytes;
        self.updatePeak();
        return true;
    }

    pub fn releaseExternal(self: *Budget, bytes: usize) void {
        self.used -= bytes;
        if (self.parentBudget()) |p| p.releaseExternal(bytes);
    }

    fn fits(self: *Budget, extra: usize) bool {
        if (extra > self.limit -| self.used) {
            self.exceeded = true;
            return false;
        }
        return true;
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (!self.fits(len)) return null;
        const ptr = self.parent.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.used += len;
        self.updatePeak();
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (new_len == memory.len) return true;
        if (new_len > memory.len) {
            const extra = new_len - memory.len;
            if (!self.fits(extra)) return false;
            if (!self.parent.rawResize(memory, alignment, new_len, ret_addr)) return false;
            self.used += extra;
            self.updatePeak();
            return true;
        }
        if (!self.parent.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.used -= memory.len - new_len;
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const extra = new_len - memory.len;
            if (!self.fits(extra)) return null;
            const ptr = self.parent.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            self.used += extra;
            self.updatePeak();
            return ptr;
        }
        const ptr = self.parent.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.used -= memory.len - new_len;
        return ptr;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(memory, alignment, ret_addr);
        self.used -= memory.len;
    }
};

test "operator budgets charge their parent and release all bytes" {
    const t = std.testing;
    var root = Budget{ .parent = t.allocator, .limit = 2048 };
    var child = Budget{ .parent = root.allocator(), .limit = 1024 };
    const a = child.allocator();
    const b = try a.alloc(u8, 1024);
    try t.expectError(error.OutOfMemory, a.alloc(u8, 1));
    try t.expect(child.exceeded and !root.exceeded);
    try t.expectEqual(1024, root.peak);
    a.free(b);
    try t.expectEqual(0, root.used);
}

test "external reservations leave spill space and charge every enclosing budget" {
    const t = std.testing;
    var root = Budget{ .parent = t.allocator, .limit = 1024 };
    var child = Budget{ .parent = root.allocator(), .limit = 2048 };
    const buf = try root.allocator().alloc(u8, 128);
    defer root.allocator().free(buf);
    try t.expect(child.reserveExternal(512, 384));
    try t.expect(!child.reserveExternal(1, 384));
    try t.expect(!child.reserveExternal(std.math.maxInt(usize), 1));
    try t.expect(!root.exceeded and !child.exceeded);
    const page = try child.allocator().alloc(u8, 384);
    try t.expectEqual(1024, root.used);
    try t.expectEqual(896, child.peak);
    child.allocator().free(page);
    child.releaseExternal(512);
    try t.expectEqual(0, child.used);
    try t.expectEqual(128, root.used);
}
