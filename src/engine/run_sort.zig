//! Stable run construction. The coordinator owns the scan, allocator, spill
//! file and sink. One optional helper borrows the high half of the indices
//! and immutable row bytes. Neither thread allocates while sorting a slice.
const std = @import("std");
const builtin = @import("builtin");
const sort = @import("external_sort.zig");
const Budget = @import("budget.zig").Budget;
const ColSpec = @import("column_table.zig").ColSpec;
const cancel = @import("cancel.zig");

pub const minimum_rows = 1024;
const supported = !builtin.single_threaded and builtin.os.tag != .wasi;
const stack_size = 128 * 1024;

pub const Context = struct {
    buf: []const u8,
    row_bytes: usize,
    schema: []const ColSpec,
    offsets: []const usize,
    keys: []const sort.SortKey,
    ling: bool,

    fn less(ctx: Context, ia: u32, ib: u32) bool {
        const a = ctx.buf[@as(usize, ia) * ctx.row_bytes ..][0..ctx.row_bytes];
        const b = ctx.buf[@as(usize, ib) * ctx.row_bytes ..][0..ctx.row_bytes];
        return sort.compareRawRows(ctx.schema, ctx.offsets, ctx.keys, ctx.ling, a, b) == .lt;
    }
};

/// Drain directly into the existing run writer. Equal keys always take
/// the earlier input slice first, regardless of which thread finished first.
pub const Indices = struct {
    ctx: Context,
    left: []const u32,
    right: []const u32 = &.{},

    pub fn next(self: *Indices) ?u32 {
        if (self.left.len == 0 and self.right.len == 0) return null;
        const take_right = self.left.len == 0 or
            (self.right.len != 0 and self.ctx.less(self.right[0], self.left[0]));
        const src = if (take_right) &self.right else &self.left;
        const index = src.*[0];
        src.* = src.*[1..];
        return index;
    }
};

pub const Worker = struct {
    thread: ?std.Thread = null,
    budget: *Budget = undefined,
    io: std.Io = undefined,
    ready: std.Io.Event = .unset,
    done: std.Io.Event = .unset,
    ctx: Context = undefined,
    items: []u32 = &.{},

    // Zig attaches an alternate signal stack on supported native targets.
    pub const bytes = stack_size + (std.options.signal_stack_size orelse 0) + @sizeOf(Worker);

    /// Attempt once per sort. Keep space for the sequential writer so a
    /// helper cannot turn a legal serial run into a budget failure.
    pub fn start(self: *Worker, budget: *Budget, io: std.Io, margin: usize) !void {
        if (!supported) return;
        if (!budget.reserveExternal(bytes, margin)) return;
        errdefer budget.releaseExternal(bytes);
        self.budget = budget;
        self.io = io;
        self.thread = std.Thread.spawn(.{ .stack_size = stack_size }, work, .{self}) catch return error.WorkerUnavailable;
    }

    pub fn stop(self: *Worker) void {
        if (!supported) return;
        const thread = self.thread orelse return;
        self.items = &.{};
        self.ready.set(self.io);
        thread.join();
        self.thread = null;
        self.budget.releaseExternal(bytes);
    }

    fn work(self: *Worker) void {
        while (true) {
            self.ready.waitUncancelable(self.io);
            self.ready.reset();
            if (self.items.len == 0) return;
            std.sort.block(u32, self.items, self.ctx, Context.less);
            self.done.set(self.io);
        }
    }

    pub fn order(self: *Worker, ctx: Context, indices: []u32, stats: *sort.SortStats) !Indices {
        if (self.thread == null or indices.len < minimum_rows) {
            std.sort.block(u32, indices, ctx, Context.less);
            return .{ .ctx = ctx, .left = indices };
        }
        const mid = indices.len / 2;
        self.ctx = ctx;
        self.items = indices[mid..];
        self.ready.set(self.io);
        // Even cancellation must reclaim the borrowed slice before the
        // caller can overwrite it, release the buffer, or signal shutdown.
        defer {
            self.done.waitUncancelable(self.io);
            self.done.reset();
        }
        try cancel.check(.sort_worker);
        std.sort.block(u32, indices[0..mid], ctx, Context.less);
        stats.parallel_runs += 1;
        stats.worker_bytes = bytes;
        return .{ .ctx = ctx, .left = indices[0..mid], .right = indices[mid..] };
    }
};
