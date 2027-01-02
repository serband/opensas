//! Fixed-size block buffer manager with strict memory budgeting and disk spill.
//!
//! Think of this as the engine's "workbench": RAM only ever holds up to
//! `max_resident_blocks` fixed-size blocks at a time. When a caller allocates
//! or pins a block while the workbench is full, the least-recently-used
//! unpinned block is written to a temporary spill file (if dirty or never
//! written before) and its RAM buffer is immediately freed.
//!
//! `spill_dir` is a parent directory chosen by the caller. The pool creates a
//! uniquely named, owner-only temporary file inside it. On creation the file is
//! unlinked (delete-pending on Windows), so the open handle keeps the spill
//! storage usable while a crash or normal close lets the OS reclaim it without
//! leaving confidential data behind. Existing directory contents are untouched.
//!
//! When `io` or `spill_dir` is null (e.g. `wasm32-wasi` browser builds without
//! a real filesystem), evicted blocks fall back to an in-memory backing store
//! so the same table, sort, and aggregation code compiles and runs everywhere.

const std = @import("std");
const builtin = @import("builtin");
const spill = @import("spill.zig");

pub const BlockId = u32;
pub const invalid_block: BlockId = std.math.maxInt(BlockId);

pub const Error = error{
    OutOfMemory,
    OutOfBufferMemory,
    InvalidBlock,
    SpillIoError,
};

pub const Stats = struct {
    memory_limit: usize = 0,
    block_size: usize = 0,
    max_resident_blocks: usize = 0,
    current_resident_bytes: usize = 0,
    peak_resident_bytes: usize = 0,
    blocks_allocated: u64 = 0,
    blocks_discarded: u64 = 0,
    active_blocks: usize = 0,
    evictions: u64 = 0,
    spills_to_disk: u64 = 0,
    reloads_from_disk: u64 = 0,
    bytes_written_disk: u64 = 0,
    bytes_read_disk: u64 = 0,
    spill_file_high_water_bytes: u64 = 0,
};

const BlockMeta = struct {
    pin_count: u32 = 0,
    dirty: bool = false,
    resident: bool = false,
    on_disk: bool = false,
    alive: bool = false,
    last_used: u64 = 0,
    /// Slot index inside `resident_list` when `resident == true`.
    resident_pos: usize = 0,
    /// Offset slot in the spill file (reused via `free_slots` when discarded).
    disk_slot: u32 = 0,
    /// Resident RAM buffer (`block_size` bytes, 8-byte aligned).
    data: ?[]align(8) u8 = null,
    /// In-memory backing buffer used only when no filesystem spill is active.
    mem_spill: ?[]align(8) u8 = null,
};

pub const BufferPool = struct {
    allocator: std.mem.Allocator,
    io: ?std.Io,
    spill_parent: ?std.Io.Dir = null,
    spill_file: ?@import("resources.zig").File = null,
    spill_file_name: ?[]u8 = null,
    spill_unlinked: bool = false,

    block_size: usize,
    memory_limit: usize,
    max_resident_blocks: usize,

    blocks: std.ArrayList(BlockMeta) = .empty,
    /// Dense list of currently resident BlockIds for fast LRU eviction.
    resident_list: std.ArrayList(BlockId) = .empty,
    /// Recycled BlockIds from `discard()`.
    free_ids: std.ArrayList(BlockId) = .empty,
    /// Recycled disk slot offsets so temporary runs don't bloat the spill file.
    free_disk_slots: std.ArrayList(u32) = .empty,
    next_disk_slot: u32 = 0,
    /// Reusable pool of evicted/freed RAM block buffers to avoid repeated OS faults.
    free_buffers: std.ArrayList([]align(8) u8) = .empty,
    keep_free_buffers: bool = false,

    clock: u64 = 0,
    stats: Stats = .{},

    fn basePool(allocator: std.mem.Allocator, io_opt: ?std.Io, memory_limit: usize, block_size: usize) BufferPool {
        const eff_block_size = std.mem.alignForward(usize, @max(block_size, 4096), 8);
        const max_blocks = @max(@as(usize, 4), memory_limit / eff_block_size);
        const eff_limit = max_blocks * eff_block_size;

        return .{
            .allocator = allocator,
            .io = io_opt,
            .block_size = eff_block_size,
            .memory_limit = eff_limit,
            .max_resident_blocks = max_blocks,
            .stats = .{
                .memory_limit = eff_limit,
                .block_size = eff_block_size,
                .max_resident_blocks = max_blocks,
            },
        };
    }

    /// Create and immediately unlink the pool's unique spill file inside an
    /// already-open candidate directory. On success the pool owns `dir`; on
    /// error the caller still owns and closes it.
    fn openSpillFile(self: *BufferPool, allocator: ?std.mem.Allocator, io: std.Io, dir: std.Io.Dir) Error!void {
        const file_perms: std.Io.File.Permissions = if (builtin.os.tag == .windows)
            .default_file
        else
            .fromMode(0o600);
        var attempt: usize = 0;
        while (attempt < 32) : (attempt += 1) {
            var nonce: [8]u8 = undefined;
            io.random(&nonce);
            const nonce_value = std.mem.readInt(u64, &nonce, .little);
            var name_buf: [64]u8 = undefined;
            const file_name = std.fmt.bufPrint(&name_buf, "opensas-ooc-spill-{x}.bin", .{nonce_value}) catch unreachable;
            const file = dir.createFile(io, file_name, .{
                .read = true,
                .exclusive = true,
                .permissions = file_perms,
            }) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return error.SpillIoError,
            };
            // A detached anonymous handle never uses the name again.
            // Do not let its random length consume the final bytes of
            // a WORK budget when the first full buffer spills.
            const name_copy = if (allocator) |a| a.dupe(u8, file_name) catch |err| {
                file.close(io);
                dir.deleteFile(io, file_name) catch {};
                return err;
            } else null;
            // The open descriptor keeps the blocks addressable; unlink now so
            // neither cleanup-on-exit nor a crash can leave the data behind.
            // Zig opens Windows files with FILE_SHARE_DELETE; NTFS supports
            // immediate delete, while other filesystems may leave deletion
            // pending until this handle closes (which a crash also performs).
            // If the OS refuses the unlink, fail before any row data is written
            // instead of silently operating without crash cleanup.
            if (dir.deleteFile(io, file_name)) |_| {
                self.spill_parent = dir;
                self.spill_file = .{ .raw = file };
                self.spill_file_name = name_copy;
                self.spill_unlinked = true;
                return;
            } else |_| {
                file.close(io);
                if (name_copy) |name| allocator.?.free(name);
                dir.deleteFile(io, file_name) catch {};
                return error.SpillIoError;
            }
        }
        return error.SpillIoError;
    }

    pub fn init(
        allocator: std.mem.Allocator,
        io_opt: ?std.Io,
        spill_dir: ?[]const u8,
        memory_limit: usize,
        block_size: usize,
    ) Error!BufferPool {
        var bp = basePool(allocator, io_opt, memory_limit, block_size);
        if (io_opt) |io| {
            if (spill_dir) |dir_path| {
                const owned_path = try allocator.dupe(u8, dir_path);
                defer allocator.free(owned_path);
                var dir = std.Io.Dir.cwd().createDirPathOpen(io, owned_path, .{}) catch return error.SpillIoError;
                errdefer dir.close(io);
                try bp.openSpillFile(allocator, io, dir);
            }
        }
        return bp;
    }

    /// Use the identical directory policy and unlink-before-write guarantee
    /// for session WORK. No pool blocks are allocated. Only the handle moves.
    pub fn anonymousFile(a: std.mem.Allocator, io: std.Io) Error!@import("resources.zig").File {
        var pool = try initAutoImpl(a, io, 0, 4096, false);
        defer pool.deinit();
        const file = pool.spill_file orelse return error.SpillIoError;
        std.debug.assert(pool.spill_unlinked);
        pool.spill_file = null;
        return file;
    }

    /// Pick a spill directory from the system policy: explicit work dir,
    /// TMPDIR/TEMP, then the platform temp directory. An explicit work dir is
    /// fail-closed: if it cannot be opened or used, do not silently spill to a
    /// temp directory. With no `io` (WASM), evicted blocks stay in memory.
    pub fn initAuto(
        allocator: std.mem.Allocator,
        io_opt: ?std.Io,
        memory_limit: usize,
        block_size: usize,
    ) Error!BufferPool {
        return initAutoImpl(allocator, io_opt, memory_limit, block_size, true);
    }

    fn initAutoImpl(allocator: std.mem.Allocator, io_opt: ?std.Io, memory_limit: usize, block_size: usize, retain_name: bool) Error!BufferPool {
        var bp = basePool(allocator, io_opt, memory_limit, block_size);
        if (io_opt) |io| {
            const candidates = spill.candidates();
            const explicit_work_dir = spill.explicitWorkDir();
            for (candidates.slice(), 0..) |root, candidate_index| {
                const must_use = explicit_work_dir != null and candidate_index == 0;
                var dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch {
                    if (must_use) return error.SpillIoError;
                    continue;
                };
                if (bp.openSpillFile(if (retain_name) allocator else null, io, dir)) |_| {
                    return bp;
                } else |err| switch (err) {
                    error.OutOfMemory => {
                        dir.close(io);
                        return err;
                    },
                    else => {
                        dir.close(io);
                        if (must_use) return error.SpillIoError;
                        continue;
                    },
                }
            }
            return error.SpillIoError;
        }
        return bp;
    }

    pub fn deinit(self: *BufferPool) void {
        for (self.blocks.items) |*b| {
            if (b.data) |buf| self.allocator.free(buf);
            if (b.mem_spill) |buf| self.allocator.free(buf);
            b.data = null;
            b.mem_spill = null;
        }
        for (self.free_buffers.items) |buf| self.allocator.free(buf);
        self.free_buffers.deinit(self.allocator);
        self.blocks.deinit(self.allocator);
        self.resident_list.deinit(self.allocator);
        self.free_ids.deinit(self.allocator);
        self.free_disk_slots.deinit(self.allocator);

        if (self.spill_file) |f| {
            if (self.io) |io| f.close(io);
            self.spill_file = null;
        }
        if (self.spill_parent) |dir| {
            if (self.io) |io| {
                if (!self.spill_unlinked) {
                    if (self.spill_file_name) |name| dir.deleteFile(io, name) catch {};
                }
                dir.close(io);
            }
            self.spill_parent = null;
        }
        if (self.spill_file_name) |name| {
            self.allocator.free(name);
            self.spill_file_name = null;
        }
    }

    /// Dynamically adjust the memory budget (e.g. while an external sort holds a
    /// temporary run buffer alongside the pool). Evicts unpinned blocks down to
    /// the new limit if needed.
    pub fn setMemoryLimit(self: *BufferPool, new_limit: usize) Error!void {
        const new_max = @max(@as(usize, 4), new_limit / self.block_size);
        self.max_resident_blocks = new_max;
        self.memory_limit = new_max * self.block_size;
        self.stats.memory_limit = self.memory_limit;
        self.stats.max_resident_blocks = new_max;
        while (self.resident_list.items.len > self.max_resident_blocks) {
            try self.evictOne();
        }
    }

    /// Allocate a new zero-initialized block and return it pinned (`pin_count = 1`).
    pub fn allocBlock(self: *BufferPool) Error!BlockId {
        try self.ensureCapacity();

        const buf = try self.acquireBuffer();
        errdefer self.allocator.free(buf);
        @memset(buf, 0);

        const disk_slot = try self.acquireDiskSlot();
        errdefer self.free_disk_slots.append(self.allocator, disk_slot) catch {};

        var id: BlockId = undefined;
        if (self.free_ids.items.len > 0) {
            id = self.free_ids.pop().?;
        } else {
            if (self.blocks.items.len >= invalid_block) return error.OutOfMemory;
            id = @intCast(self.blocks.items.len);
            try self.blocks.append(self.allocator, .{});
        }

        const res_pos = self.resident_list.items.len;
        try self.resident_list.append(self.allocator, id);

        self.clock += 1;
        self.blocks.items[id] = .{
            .pin_count = 1,
            .dirty = true,
            .resident = true,
            .on_disk = false,
            .alive = true,
            .last_used = self.clock,
            .resident_pos = res_pos,
            .disk_slot = disk_slot,
            .data = buf,
            .mem_spill = null,
        };

        self.stats.blocks_allocated += 1;
        self.stats.active_blocks += 1;
        self.recordResidentChange();
        return id;
    }

    /// Pin an existing block in RAM and return its mutable byte slice.
    pub fn pin(self: *BufferPool, id: BlockId) Error![]align(8) u8 {
        if (id >= self.blocks.items.len or !self.blocks.items[id].alive) return error.InvalidBlock;

        self.clock += 1;
        if (self.blocks.items[id].resident) {
            const b = &self.blocks.items[id];
            b.pin_count += 1;
            b.last_used = self.clock;
            return b.data.?;
        }

        // Block was evicted — make room first, then reload it.
        try self.ensureCapacity();
        const buf = try self.acquireBuffer();
        errdefer self.allocator.free(buf);

        if (self.blocks.items[id].mem_spill) |ms| {
            @memcpy(buf, ms);
            self.allocator.free(ms);
            self.blocks.items[id].mem_spill = null;
        } else if (self.blocks.items[id].on_disk) {
            const file = self.spill_file orelse return error.SpillIoError;
            const io = self.io orelse return error.SpillIoError;
            const offset: u64 = @as(u64, self.blocks.items[id].disk_slot) * @as(u64, self.block_size);
            const n = file.readPositionalAll(io, buf, offset) catch return error.SpillIoError;
            if (n < self.block_size) return error.SpillIoError;
            self.stats.reloads_from_disk += 1;
            self.stats.bytes_read_disk += self.block_size;
        } else {
            @memset(buf, 0);
        }

        const res_pos = self.resident_list.items.len;
        try self.resident_list.append(self.allocator, id);

        const b = &self.blocks.items[id];
        b.data = buf;
        b.resident = true;
        b.resident_pos = res_pos;
        b.pin_count = 1;
        b.last_used = self.clock;
        self.recordResidentChange();
        return buf;
    }

    /// Release one pin on `id`. If `dirty` is true, mark it as modified so it
    /// will be written to disk before eviction.
    pub fn unpin(self: *BufferPool, id: BlockId, dirty: bool) void {
        if (id >= self.blocks.items.len) return;
        const b = &self.blocks.items[id];
        if (!b.alive) return;
        std.debug.assert(b.pin_count > 0);
        b.pin_count -= 1;
        if (dirty) b.dirty = true;
    }

    /// Free a block's RAM buffer and recycle its disk slot immediately.
    pub fn discard(self: *BufferPool, id: BlockId) void {
        if (id >= self.blocks.items.len) return;
        const b = &self.blocks.items[id];
        if (!b.alive) return;
        std.debug.assert(b.pin_count == 0);

        if (b.resident) {
            self.removeResident(id);
            if (b.data) |buf| {
                self.releaseBuffer(buf);
                b.data = null;
            }
            b.resident = false;
            self.recordResidentChange();
        }
        if (b.mem_spill) |ms| {
            self.allocator.free(ms);
            b.mem_spill = null;
        }
        const slot = b.disk_slot;
        b.* = .{};
        self.free_disk_slots.append(self.allocator, slot) catch {};
        self.free_ids.append(self.allocator, id) catch {};
        self.stats.blocks_discarded += 1;
        self.stats.active_blocks -= 1;
    }

    pub fn getStats(self: *const BufferPool) Stats {
        return self.stats;
    }

    fn ensureCapacity(self: *BufferPool) Error!void {
        while (self.resident_list.items.len >= self.max_resident_blocks) {
            try self.evictOne();
        }
    }

    fn evictOne(self: *BufferPool) Error!void {
        var victim: ?BlockId = null;
        var oldest_ts: u64 = std.math.maxInt(u64);
        for (self.resident_list.items) |cand| {
            const b = &self.blocks.items[cand];
            if (b.pin_count == 0 and b.last_used < oldest_ts) {
                oldest_ts = b.last_used;
                victim = cand;
            }
        }
        const vid = victim orelse return error.OutOfBufferMemory;
        const b = &self.blocks.items[vid];
        const buf = b.data.?;

        if (self.spill_file) |*file| {
            if (b.dirty or !b.on_disk) {
                const io = self.io orelse return error.SpillIoError;
                const offset: u64 = @as(u64, b.disk_slot) * @as(u64, self.block_size);
                file.writePositionalAll(io, buf, offset) catch return error.SpillIoError;
                b.on_disk = true;
                b.dirty = false;
                self.stats.spills_to_disk += 1;
                self.stats.bytes_written_disk += self.block_size;
                const end_pos = offset + self.block_size;
                if (end_pos > self.stats.spill_file_high_water_bytes) {
                    self.stats.spill_file_high_water_bytes = end_pos;
                }
            }
            self.releaseBuffer(buf);
        } else {
            // No filesystem (e.g. WASM): move bytes to non-resident backing slice.
            b.mem_spill = buf;
        }

        b.data = null;
        b.resident = false;
        self.removeResident(vid);
        self.stats.evictions += 1;
        self.recordResidentChange();
    }

    fn removeResident(self: *BufferPool, id: BlockId) void {
        const pos = self.blocks.items[id].resident_pos;
        const last_idx = self.resident_list.items.len - 1;
        if (pos != last_idx) {
            const moved_id = self.resident_list.items[last_idx];
            self.resident_list.items[pos] = moved_id;
            self.blocks.items[moved_id].resident_pos = pos;
        }
        _ = self.resident_list.pop();
    }

    fn acquireBuffer(self: *BufferPool) Error![]align(8) u8 {
        if (self.free_buffers.items.len > 0) return self.free_buffers.pop().?;
        return self.allocator.alignedAlloc(u8, .fromByteUnits(8), self.block_size);
    }

    fn releaseBuffer(self: *BufferPool, buf: []align(8) u8) void {
        if (self.keep_free_buffers and self.free_buffers.items.len < 4) {
            self.free_buffers.append(self.allocator, buf) catch self.allocator.free(buf);
        } else {
            self.allocator.free(buf);
        }
    }

    fn acquireDiskSlot(self: *BufferPool) Error!u32 {
        if (self.free_disk_slots.items.len > 0) return self.free_disk_slots.pop().?;
        const s = self.next_disk_slot;
        self.next_disk_slot += 1;
        return s;
    }

    fn recordResidentChange(self: *BufferPool) void {
        const cur = self.resident_list.items.len * self.block_size;
        self.stats.current_resident_bytes = cur;
        if (cur > self.stats.peak_resident_bytes) {
            self.stats.peak_resident_bytes = cur;
        }
    }
};
