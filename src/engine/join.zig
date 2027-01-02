//! Ordered lookup join. Keep left scan order and every matching right row
//! in source order. A duplicate run can span arbitrarily many disk pages.
//! The right projection starts with the equality columns in ON order.
const std = @import("std");
const batch = @import("batch.zig");
const ct = @import("column_table.zig");
const order = @import("order.zig");
const SortKey = @import("external_sort.zig").SortKey;
const Spool = @import("work.zig").Spool;
const Value = @import("../value.zig").Value;
const Budget = @import("budget.zig").Budget;

pub const Metrics = struct {
    rows: usize = 0,
    runs: usize = 0,
    sort_write: u64 = 0,
    sort_read: u64 = 0,
    index_write: u64 = 0,
    index_read: u64 = 0,
    reused_work: bool = false,
    reused_indexes: usize = 0,
};

fn ceiling(n: usize, divisor: usize) usize {
    return n / divisor + @as(usize, @intFromBool(n % divisor != 0));
}

pub const Index = struct {
    spool: Spool = .{},
    borrowed: ?@import("resources.zig").File = null,
    resident: ?[]const u8 = null,
    shared: bool = false,
    schema: []const ct.ColSpec,
    keys: usize,
    key_bytes: usize,
    samples: []u8 = &.{},
    minimum: []u8 = &.{},
    stride: usize = 1,
    // Divide the existing write buffer into up to four read pages.
    // Range bounds and the two partial reductions revisit opposite ends.
    pages: [4]usize = @splat(std.math.maxInt(usize)),
    next_page: usize = 0,
    active_page: usize = 0,
    rows_per_page: usize = 0,
    cursor: usize = 0,
    stats: Metrics = .{},

    pub fn deinit(self: *Index) void {
        if (!self.shared) {
            self.spool.a.free(self.minimum);
            self.spool.a.free(self.samples);
        }
        self.spool.deinit();
    }

    /// Fork a sealed index. The builder outlives every reader. Borrow the
    /// sparse directory and immutable records, never a mutable disk page.
    pub fn reader(self: *const Index, budget: *Budget, schema: []const ct.ColSpec) !Index {
        if (self.spool.failed or self.spool.rows != self.stats.rows or
            self.schema.len != schema.len) return error.SchemaMismatch;
        for (self.schema, schema) |x, y| {
            if (x.kind != y.kind or x.width != y.width) return error.SchemaMismatch;
        }
        var index = Index{
            .schema = schema,
            .keys = self.keys,
            .key_bytes = self.key_bytes,
            .samples = self.samples,
            .minimum = self.minimum,
            .stride = self.stride,
            .stats = .{ .rows = self.stats.rows, .reused_work = self.stats.reused_work },
            .shared = true,
            .borrowed = self.spool.file orelse self.borrowed,
        };
        if (index.borrowed != null) {
            if (self.spool.used != 0) return error.UnfinishedWrite;
            try index.spool.init(budget, self.spool.io, self.spool.width);
        } else {
            index.resident = self.resident orelse self.spool.buf[0..self.spool.used];
            index.spool.width = self.spool.width;
        }
        index.spool.rows = self.spool.rows;
        return index;
    }

    /// Sink for a known number of ordered rows from another operator.
    /// Schema must outlive the index. Finish the spool before reading.
    pub fn init(budget: *Budget, io: std.Io, schema: []const ct.ColSpec, keys: usize, count: usize) !Index {
        if (keys == 0 or keys > schema.len) return error.SchemaMismatch;
        var index = Index{
            .schema = schema,
            .keys = keys,
            .key_bytes = try ct.rowByteWidth(schema[0..keys]),
        };
        try index.spool.init(budget, io, try ct.rowByteWidth(schema));
        errdefer index.deinit();
        index.stats.rows = count;
        try index.allocateSamples(budget);
        return index;
    }

    fn allocateSamples(index: *Index, budget: *Budget) !void {
        const count = index.stats.rows;
        const a = budget.allocator();
        const capacity = index.spool.buf.len / index.spool.width;
        if (count > capacity) {
            // Sample only keys. A larger input increases the distance
            // between samples once the directory reaches its memory cap.
            const slots = @max(1, (budget.limit - budget.used) / 12 / index.key_bytes);
            index.stride = @max(1, @min(capacity, 4096 / index.spool.width), ceiling(count, slots));
            index.minimum = try a.alloc(u8, index.key_bytes);
            index.samples = try a.alloc(u8, try std.math.mul(usize, index.key_bytes, ceiling(count, index.stride)));
        }
    }

    /// A reduction only knows the distinct count after the final merge.
    /// Index the existing sorted buffer without writing another copy.
    pub fn indexSorted(self: *Index, budget: *Budget) !void {
        self.stats.rows = self.spool.rows;
        try self.allocateSamples(budget);
        if (self.samples.len == 0) return;
        self.sample(0, try self.row(0));
        var end: usize = 0;
        while (end < self.spool.rows) {
            end = @min(end +| self.stride, self.spool.rows);
            self.sample(end - 1, try self.row(end - 1));
        }
    }

    pub fn build(budget: *Budget, io: std.Io, source: batch.Source, p: batch.Projection, keys: usize) !Index {
        if (keys == 0 or keys > p.schema.len) return error.SchemaMismatch;
        const count = source.count() orelse return error.UnknownCount;
        const a = budget.allocator();
        var index = try init(budget, io, p.schema, keys, count);
        errdefer index.deinit();
        if (count == 0) return index;
        const by = try a.alloc(SortKey, keys);
        defer a.free(by);
        for (by, 0..) |*key, i| key.* = .{ .col = i };
        var scan = try batch.Scan.open(budget, source, p, .all, 1024);
        defer scan.batch.deinit();
        if (source == .work and index.samples.len > 0 and try index.reuseWork(a, &scan, by)) return index;
        const sorted = try order.execute(budget, io, &scan, &index, .{ .keys = by });
        if (scan.rows != count or index.spool.rows != count) return error.IncompleteRead;
        try index.spool.finishWrites();
        try @import("cancel.zig").check(.index_build);
        index.stats = .{
            .rows = count,
            .runs = sorted.stats.runs_created,
            .sort_write = sorted.pool.bytes_written_disk,
            .sort_read = sorted.pool.bytes_read_disk,
            .index_write = index.spool.written,
        };
        return index;
    }

    /// A WORK member already in the required layout and order can serve
    /// as its own index. Verify every adjacent key before borrowing it.
    fn reuseWork(self: *Index, a: std.mem.Allocator, scan: *batch.Scan, by: []const SortKey) !bool {
        const file = scan.source.work.work_file.?;
        const p = scan.batch.projection;
        // A leading projection has the same offsets even if the file
        // contains extra trailing columns. Read using its physical stride.
        if (file.width > self.spool.buf.len) return false;
        for (p.columns, 0..) |col, i| if (col != i) return false;
        const prev = try a.alloc(u8, self.key_bytes);
        defer a.free(prev);
        const raw = self.spool.buf[0..file.width];
        var rows = batch.Rows{ .scan = scan };
        var n: usize = 0;
        while (try rows.nextRawInto(raw)) : (n += 1) {
            if (n != 0 and @import("external_sort.zig").compareRawRows(self.schema, file.offsets, by, false, prev, raw) == .gt) {
                scan.rewind();
                return false;
            }
            @memcpy(prev, raw[0..self.key_bytes]);
            self.sample(n, raw);
        }
        if (n != file.rows) return error.IncompleteRead;
        self.borrowed = file.handle;
        self.spool.width = file.width;
        self.spool.rows = n;
        self.stats.reused_work = true;
        return true;
    }

    fn sample(self: *Index, n: usize, raw: []const u8) void {
        if (self.samples.len == 0) return;
        if (n == 0) @memcpy(self.minimum, raw[0..self.key_bytes]);
        if ((n + 1) % self.stride != 0 and n + 1 != self.stats.rows) return;
        const offset = n / self.stride * self.key_bytes;
        @memcpy(self.samples[offset..][0..self.key_bytes], raw[0..self.key_bytes]);
    }

    pub fn appendRawRow(self: *Index, raw: []const u8) !void {
        if (raw.len != self.spool.width) return error.SchemaMismatch;
        self.sample(self.spool.rows, raw);
        @memcpy(try self.spool.reserve(), raw);
    }

    /// A reorder can replace the backing spool while retaining the index.
    pub fn invalidatePages(self: *Index) void {
        self.pages = @splat(std.math.maxInt(usize));
        self.next_page = 0;
        self.active_page = 0;
        self.rows_per_page = 0;
    }

    /// Once sealed, reuse the write buffer for reads. No second copy of
    /// the table is needed, including when it fits entirely in this buffer.
    pub fn row(self: *Index, n: usize) ![]const u8 {
        try @import("cancel.zig").check(.index_probe);
        if (n >= self.spool.rows) return error.IncompleteRead;
        const width = self.spool.width;
        // Most probes walk consecutive cells of the same page. Compute
        // the division and search page tags only on a change of page.
        const start = self.pages[self.active_page];
        if (n >= start and n - start < self.rows_per_page) {
            const offset = self.active_page * self.rows_per_page + (n - start);
            return self.spool.buf[offset * width ..][0..width];
        }
        if (self.resident) |bytes| return bytes[n * width ..][0..width];
        const file = self.spool.file orelse self.borrowed orelse return self.spool.buf[n * width ..][0..width];
        return self.pageRow(file, n, width);
    }

    fn pageRow(self: *Index, file: @import("resources.zig").File, n: usize, width: usize) ![]const u8 {
        const capacity = self.spool.buf.len / width;
        const per_page = @min(capacity, self.stride);
        const first = n / per_page * per_page;
        const slots = @min(self.pages.len, capacity / per_page);
        const slot = for (self.pages[0..slots], 0..) |page, i| {
            if (page == first) break i;
        } else blk: {
            const i = self.next_page;
            const rows = @min(per_page, self.spool.rows - first);
            const buf = self.spool.buf[i * per_page * width ..][0 .. rows * width];
            const offset = try std.math.mul(u64, first, width);
            self.pages[i] = std.math.maxInt(usize);
            if (try file.readPositionalAll(self.spool.io, buf, offset) != buf.len) return error.IncompleteRead;
            self.pages[i] = first;
            self.next_page = if (i + 1 == slots) 0 else i + 1;
            self.stats.index_read += buf.len;
            break :blk i;
        };
        self.active_page = slot;
        self.rows_per_page = per_page;
        return self.spool.buf[(slot * per_page + (n - first)) * width ..][0..width];
    }

    /// Borrow an endpoint of a sorted single-column relation. ANY and
    /// ALL comparisons need only its smallest and largest values.
    pub fn endpoint(self: *Index, last: bool) !Value {
        const raw = try self.row(if (last) self.stats.rows - 1 else 0);
        return if (self.schema[0].kind == .num) .{ .num = ct.readF64(raw) } else .{ .str = ct.trimTrailingSpaces(raw) };
    }

    fn compare(self: *const Index, raw: []const u8, left: []const Value) std.math.Order {
        var pos: usize = 0;
        for (self.schema[0..left.len], left) |c, v| {
            const bytes = raw[pos..][0..c.width];
            const result = switch (c.kind) {
                .num => ct.cmpNumF64(ct.readF64(bytes), v.num),
                .char => ct.cmpCharBytes(bytes, v.str, false),
            };
            if (result != .eq) return result;
            pos += c.width;
        }
        return .eq;
    }

    /// First matching row number, without changing the sequential cursor.
    pub fn find(self: *Index, key: []const Value) !?usize {
        if (key.len != self.keys) return error.SchemaMismatch;
        const n = try self.bound(key, false);
        if (n == self.spool.rows or self.compare(try self.row(n), key) != .eq) return null;
        return n;
    }

    pub fn seek(self: *Index, left: []const Value) !void {
        const key = left[0..self.keys];
        self.cursor = if (self.minimum.len != 0 and self.compare(self.minimum, key) == .gt)
            self.spool.rows
        else
            try self.bound(key, false);
    }

    /// Lower bound (>=) or upper bound (>) on a leading key prefix.
    /// Search the last key of each page first, even for runs of ties
    /// spanning several pages. Only the boundary page needs a read.
    pub fn bound(self: *Index, key: []const Value, upper: bool) !usize {
        std.debug.assert(key.len <= self.keys);
        if (key.len == 0) return if (upper) self.spool.rows else 0;
        var lo: usize = 0;
        var hi = self.spool.rows;
        if (self.samples.len > 0) {
            const first = self.compare(self.minimum, key);
            if (first == .gt or (!upper and first == .eq)) return 0;
            hi = self.samples.len / self.key_bytes;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const cmp = self.compare(self.samples[mid * self.key_bytes ..], key);
                if (cmp == .lt or (upper and cmp == .eq))
                    lo = mid + 1
                else
                    hi = mid;
            }
            lo = @min(self.spool.rows, lo *| self.stride);
            hi = @min(self.spool.rows, lo +| self.stride);
        }
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const cmp = self.compare(try self.row(mid), key);
            if (cmp == .lt or (upper and cmp == .eq)) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Character cells borrow the current index page until the next call.
    pub fn next(self: *Index, left: []const Value, right: []Value) !bool {
        if (self.cursor == self.spool.rows) return false;
        const raw = try self.row(self.cursor);
        if (self.compare(raw, left[0..self.keys]) != .eq) return false;
        self.decode(raw, right);
        return true;
    }

    pub fn nextUntil(self: *Index, end: usize, right: []Value) !bool {
        if (self.cursor >= end) return false;
        self.decode(try self.row(self.cursor), right);
        return true;
    }

    fn decode(self: *Index, raw: []const u8, right: []Value) void {
        self.cursor += 1;
        var pos: usize = 0;
        for (self.schema, right) |c, *v| {
            const bytes = raw[pos..][0..c.width];
            v.* = switch (c.kind) {
                .num => .{ .num = ct.readF64(bytes) },
                .char => .{ .str = ct.trimTrailingSpaces(bytes) },
            };
            pos += c.width;
        }
    }
};

const agg = @import("aggregate.zig");
const Acc = agg.Accumulator;

/// A capped tree over consecutive blocks of the index. A lookup reads
/// only the incomplete blocks at its edges. All interior blocks are
/// combined in memory without a second spill file.
pub const RangeSummary = struct {
    nodes: []Acc = &.{},
    stride: usize = 1,
    offset: usize = 0,

    pub fn deinit(self: RangeSummary, a: std.mem.Allocator) void {
        a.free(self.nodes);
    }

    fn merge(x: Acc, y: Acc) Acc {
        if (x.frequency == 0) return y;
        if (y.frequency == 0) return x;
        var z = Acc{ .frequency = x.frequency + y.frequency, .n = x.n + y.n, .sum = x.sum + y.sum };
        // SQL ignores missing values unless the whole range is missing.
        const left = if (x.n == 0 and y.n != 0) y else x;
        const right = if (y.n == 0 and x.n != 0) x else y;
        z.min = if (ct.cmpNumF64(left.min, right.min) == .gt) right.min else left.min;
        z.max = if (ct.cmpNumF64(left.max, right.max) == .lt) right.max else left.max;
        return z;
    }

    pub fn build(index: *Index, budget: *Budget, col: usize, stat: agg.Stat) !?RangeSummary {
        const n = index.stats.rows;
        const available = (budget.limit - budget.used) / 12 / (2 * @sizeOf(Acc));
        const leaves = @max(1, @min(available, ceiling(n, 32)));
        const a = budget.allocator();
        const self = RangeSummary{
            .nodes = try a.alloc(Acc, 2 * leaves),
            .stride = @max(1, ceiling(n, leaves)),
            .offset = try ct.rowByteWidth(index.schema[0..col]),
        };
        errdefer self.deinit(a);
        @memset(self.nodes, .{});
        var remaining: u64 = 1 << 53;
        for (0..n) |i| {
            const x = ct.readF64((try index.row(i))[self.offset..]);
            if ((stat == .sum or stat == .mean) and !std.math.isNan(x)) {
                // Reordering an inexact sum changes its rounding. Require
                // every partial sum to fit an exact binary fixed point grid.
                const scaled = @abs(x) * 65536;
                if (scaled > @as(f64, @floatFromInt(remaining)) or @trunc(scaled) != scaled) {
                    self.deinit(a);
                    return null;
                }
                remaining -= @intFromFloat(scaled);
            }
            self.nodes[leaves + i / self.stride].update(x);
        }
        var i = leaves;
        while (i > 1) {
            i -= 1;
            self.nodes[i] = merge(self.nodes[2 * i], self.nodes[2 * i + 1]);
        }
        return self;
    }

    pub fn reduce(self: RangeSummary, index: *Index, start: usize, end: usize) !Acc {
        var total = Acc{};
        var lo = start;
        var hi = end;
        while (lo < hi and lo % self.stride != 0) : (lo += 1)
            total.update(ct.readF64((try index.row(lo))[self.offset..]));
        while (lo < hi and hi % self.stride != 0) {
            hi -= 1;
            total.update(ct.readF64((try index.row(hi))[self.offset..]));
        }
        var l = lo / self.stride + self.nodes.len / 2;
        var r = hi / self.stride + self.nodes.len / 2;
        while (l < r) {
            if (l % 2 == 1) {
                total = merge(total, self.nodes[l]);
                l += 1;
            }
            if (r % 2 == 1) {
                r -= 1;
                total = merge(total, self.nodes[r]);
            }
            l /= 2;
            r /= 2;
        }
        return total;
    }
};

/// RIGHT and FULL joins replay the right input in original order. All
/// occurrences of an equality key share the bit of its first sorted row.
/// Keep the bitmap resident when possible and page it for larger inputs.
pub const Matches = struct {
    a: std.mem.Allocator,
    io: std.Io,
    buf: []u8,
    file: ?@import("resources.zig").File = null,
    first: usize = 0,
    dirty: bool = false,

    pub fn init(budget: *Budget, io: std.Io, rows: usize) !Matches {
        const bytes = ceiling(rows, 8);
        const allowance = (budget.limit - budget.used) / 8;
        const a = budget.allocator();
        const size = if (bytes <= allowance) bytes else @max(1, @min(4096, allowance));
        var m = Matches{ .a = a, .io = io, .buf = try a.alloc(u8, size) };
        errdefer m.deinit();
        @memset(m.buf, 0);
        if (size < bytes) {
            m.file = try @import("buffer_pool.zig").BufferPool.anonymousFile(a, io);
            // Initialize even the final short page, so every later page
            // read is exact and unexpected truncation is a hard failure.
            var offset: usize = 0;
            while (offset < bytes) : (offset += size)
                try m.file.?.writePositionalAll(io, m.buf, offset);
        }
        return m;
    }

    pub fn deinit(self: *Matches) void {
        if (self.file) |f| f.close(self.io);
        self.a.free(self.buf);
    }

    fn byte(self: *Matches, pos: usize) !*u8 {
        const i = pos / 8;
        if (i < self.first or i >= self.first + self.buf.len) {
            const f = &(self.file orelse return error.IndexOutOfRange);
            if (self.dirty) try f.writePositionalAll(self.io, self.buf, self.first);
            self.first = i / self.buf.len * self.buf.len;
            if (try f.readPositionalAll(self.io, self.buf, self.first) != self.buf.len) return error.IncompleteRead;
            self.dirty = false;
        }
        return &self.buf[i - self.first];
    }

    pub fn clear(self: *Matches, rows: usize) !void {
        @memset(self.buf, 0);
        self.first = 0;
        self.dirty = false;
        if (self.file) |*file| {
            var offset: usize = 0;
            while (offset < ceiling(rows, 8)) : (offset += self.buf.len)
                try file.writePositionalAll(self.io, self.buf, offset);
        }
    }

    pub fn mark(self: *Matches, pos: usize) !void {
        const b = try self.byte(pos);
        const mask = @as(u8, 1) << @as(u3, @truncate(pos));
        if (b.* & mask == 0) {
            b.* |= mask;
            self.dirty = true;
        }
    }

    pub fn contains(self: *Matches, pos: usize) !bool {
        return (try self.byte(pos)).* & (@as(u8, 1) << @as(u3, @truncate(pos))) != 0;
    }
};

test "sealed index readers isolate positions and page borrows without rewriting records" {
    const t = std.testing;
    const schema = [_]ct.ColSpec{ ct.ColSpec.num("id"), ct.ColSpec.char("tag", 8) };
    var budget = Budget{ .parent = t.allocator, .limit = 128 * 1024 };
    const resources = @import("resources.zig");
    var counts = resources.Counters{};
    const saved = resources.active;
    resources.active = &counts;
    defer resources.active = saved;
    for ([_]usize{ 0, 4, 1101 }) |n| {
        {
            var owner = try Index.init(&budget, t.io, &schema, 1, n);
            defer owner.deinit();
            for (0..n) |i| {
                var raw: [16]u8 = undefined;
                ct.writeF64(&raw, @floatFromInt(i / 2));
                ct.writeCharPadded(raw[8..], if (i % 2 == 0) "even" else "odd");
                try owner.appendRawRow(&raw);
            }
            if (owner.spool.file != null)
                try t.expectError(error.UnfinishedWrite, owner.reader(&budget, &schema));
            try owner.spool.finishWrites();
            const before = counts.temp_written;
            const expected = if (n > 1024) n * 16 else 0;
            try t.expectEqual(expected, counts.work_live);
            try t.expectError(error.SchemaMismatch, owner.reader(&budget, &.{ schema[0], ct.ColSpec.num("bad") }));
            {
                var other = try owner.reader(&budget, &schema);
                defer other.deinit();
                try t.expectEqual(0, other.stats.index_write);
                var cells: [2]Value = undefined;
                const key = [_]Value{.{ .num = 0 }};
                if (n == 0) {
                    try t.expect(!try other.next(&key, &cells));
                } else {
                    try t.expect(try owner.next(&key, &cells));
                    const held = cells[1].str;
                    try t.expectEqual(0, other.cursor);
                    const last: f64 = @floatFromInt((n - 1) / 2);
                    try other.seek(&.{.{ .num = last }});
                    try t.expect(try other.next(&.{.{ .num = last }}, &cells));
                    try t.expectEqual(last, cells[0].num);
                    try t.expectEqualStrings("even", held);
                    try t.expect(try owner.next(&key, &cells));
                    try t.expectEqualStrings("odd", cells[1].str);
                    if (n > 1024) {
                        _ = try other.row(0);
                        const read = other.stats.index_read;
                        for (0..8) |_| {
                            _ = try other.row(n - 1);
                            _ = try other.row(0);
                        }
                        try t.expectEqual(read, other.stats.index_read);
                        other.invalidatePages();
                        try t.expectEqual(0, ct.readF64(try other.row(0)));
                        try t.expect(other.stats.index_read > read);
                        try t.expectError(error.IncompleteRead, other.row(n));
                    }
                }
            }
            try t.expectEqual(before, counts.temp_written);
            try t.expectEqual(expected, counts.work_live);
            if (n > 0) try t.expectEqual(0, ct.readF64(try owner.row(0)));
        }
        try t.expectEqual(0, counts.work_live);
        try t.expectEqual(0, budget.used);
    }
}
