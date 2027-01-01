//! Replayable CLASS membership. Small dictionaries never open a file.
//! On dictionary pressure, sort projected keys and fold adjacent rows.
//! Only distinct levels survive. A second index is needed only when the
//! requested display order differs from membership order.
const std = @import("std");
const stream = @import("stream.zig");
const classes = stream.classes;
const Value = @import("../value.zig").Value;
const Budget = @import("../engine/budget.zig").Budget;
const Index = @import("../engine/join.zig").Index;
const work = @import("../engine/work.zig");
const ct = @import("../engine/column_table.zig");
const order = @import("../engine/order.zig");
const SortKey = @import("../engine/external_sort.zig").SortKey;
const num = ct.ColSpec.num;

pub const Options = struct {
    column: usize,
    policy: stream.selection.Policy = .{},
    membership: classes.Dictionary.Membership = .{},
    ordering: classes.Order = .formatted,
    ties: classes.FreqTies = .internal,
};

pub const Store = struct {
    budget: *Budget,
    io: std.Io,
    options: Options,
    child: Budget,
    dict: classes.Dictionary,
    resident: ?[]const classes.Level = null,
    levels: ?Index = null,
    ranks: ?Index = null,
    schema: [5]ct.ColSpec = undefined,
    rank_schema: [3]ct.ColSpec = undefined,
    count: usize = 0,
    owners: usize = 1,

    /// Reads from the start, leaving the reader rewound on success or error.
    /// Only the display format is needed after discovery. User-defined
    /// VALUE formats are owned by the dictionary. PICTURE and nested
    /// labels still require the session catalog.
    pub fn build(budget: *Budget, io: std.Io, reader: *stream.Reader, options: Options) !*Store {
        if (options.column >= reader.cells.len) return error.SchemaMismatch;
        reader.rewind();
        defer reader.rewind();
        const a = budget.allocator();
        var column = reader.descriptor.columns.items[options.column];
        // Index schemas and the dictionary can outlive the training data.
        column.name = "class";
        column.informat = null;
        column.label = null;
        const self = try a.create(Store);
        if (column.format) |fmt| column.format = a.dupe(u8, fmt) catch |err| {
            a.destroy(self);
            return err;
        };
        self.* = .{
            .budget = budget,
            .io = io,
            .options = options,
            .child = .{ .parent = a, .limit = (budget.limit - budget.used) / 3 },
            .dict = undefined,
        };
        self.dict = classes.Dictionary.init(self.child.allocator(), column, options.membership);
        errdefer self.deinit();
        defer self.options.policy.missing_columns = &.{};
        if (try self.tryResident(reader)) return self;
        self.dict.deinit();
        self.dict = classes.Dictionary.init(a, column, options.membership);
        try @import("model_format.zig").capture(&self.dict);
        reader.rewind();
        try self.external(reader);
        return self;
    }

    /// Scorers and training readers can share the same disk index.
    /// Like lookup(), reference management is single-threaded.
    pub fn retain(self: *Store) void {
        self.owners += 1;
    }

    pub fn deinit(self: *Store) void {
        self.owners -= 1;
        if (self.owners != 0) return;
        if (self.dict.column.format) |fmt| self.budget.allocator().free(fmt);
        if (self.ranks) |*index| index.deinit();
        if (self.levels) |*index| index.deinit();
        self.dict.deinit();
        self.budget.allocator().destroy(self);
    }

    pub fn diskBytes(self: *const Store) u64 {
        return (if (self.levels) |idx| idx.spool.written else 0) +
            (if (self.ranks) |idx| idx.spool.written else 0);
    }

    fn tryResident(self: *Store, reader: *stream.Reader) !bool {
        @import("model_format.zig").capture(&self.dict) catch |err| {
            if (err == error.OutOfMemory and self.child.exceeded) return false;
            return err;
        };
        const o = self.options;
        while (try reader.nextSelected(o.policy)) |row| {
            _ = self.dict.add(row.cells[o.column], row.frequency.num, row.source_number - 1) catch |err| {
                if (err == error.OutOfMemory and self.child.exceeded) return false;
                return err;
            };
        }
        self.resident = self.dict.seal(o.ordering, o.ties) catch |err| {
            if (err == error.OutOfMemory and self.child.exceeded) return false;
            return err;
        };
        self.count = self.resident.?.len;
        return true;
    }

    /// Raw numbers key themselves. For formatted levels preserve the byte
    /// length too: TRUNCATE can end a label on a significant space.
    fn nkeys(self: *const Store) usize {
        return if (self.dict.raw_numeric) 1 else 2;
    }

    fn columns(self: *const Store) []const ct.ColSpec {
        return self.schema[0..if (self.dict.raw_numeric) @as(usize, 3) else 5];
    }

    fn keyOrder(self: *const Store) []const SortKey {
        return if (self.dict.raw_numeric) &.{.{ .col = 0 }} else &.{ .{ .col = 0 }, .{ .col = 1 } };
    }

    // No BEST formatting on numeric sort input or repeated numeric probes.
    fn membershipKey(self: *Store, original: Value) !?classes.Dictionary.Key {
        if (!self.dict.raw_numeric) return self.dict.key(original);
        const value = try self.dict.normalize(original) orelse return null;
        return .{ .value = value, .label = "", .found = null };
    }

    pub fn lookup(self: *Store, original: Value) !?usize {
        if (self.resident != null) return self.dict.lookup(original);
        const k = try self.membershipKey(original) orelse return null;
        const key: []const Value = if (self.dict.raw_numeric) &.{k.value} else &.{ .{ .str = k.label }, .{ .num = @floatFromInt(k.label.len) } };
        if (self.ranks) |*index| {
            const n = try index.find(key) orelse return null;
            return @intFromFloat(ct.readF64((try index.row(n))[index.key_bytes..]));
        }
        return self.levels.?.find(key);
    }

    /// Borrowed until the next lookup or level call. No row-to-level array.
    pub fn level(self: *Store, rank: usize) !classes.Level {
        if (rank >= self.count) return error.InvalidRank;
        if (self.resident) |items| return items[rank];
        if (self.levels == null) return error.LevelUnavailable; // Restored scoring keys have ranks only.
        const raw = try self.levels.?.row(rank);
        const end = raw.len - 16;
        const value: Value = if (self.dict.column.type == .num)
            .{ .num = ct.readF64(raw[end - 8 ..]) }
        else
            .{ .str = ct.trimTrailingSpaces(raw[self.schema[0].width + 8 .. end]) };
        const label = if (self.dict.raw_numeric) (try self.dict.key(value)).?.label else raw[0..@intFromFloat(ct.readF64(raw[self.schema[0].width..]))];
        return .{ .value = value, .label = label, .frequency = ct.readF64(raw[end..]), .first_row = @intFromFloat(ct.readF64(raw[end + 8 ..])) };
    }

    fn external(self: *Store, reader: *stream.Reader) !void {
        const o = self.options;
        var raw = reader.rows.scan.batch.projection.schema[o.column];
        raw.name = "class";
        if (self.dict.raw_numeric) {
            self.schema[0..3].* = .{ raw, num("frequency"), num("first") };
        } else {
            // User formats may be wider than the input column. Measure
            // actual output before allocating fixed-width sort records.
            var width: usize = 1;
            while (try reader.nextSelected(o.policy)) |row| {
                if (row.frequency.num == 0) continue;
                const k = try self.dict.key(row.cells[o.column]) orelse continue;
                width = @max(width, k.label.len);
            }
            reader.rewind();
            self.schema = .{ ct.ColSpec.char("label", width), num("length"), raw, num("frequency"), num("first") };
        }
        const schema = self.columns();
        self.levels = try Index.init(self.budget, self.io, schema, self.nkeys(), 0);
        const levels = &self.levels.?;
        var input = Input{ .reader = reader, .store = self };
        var fold = Fold{ .index = levels, .numeric = raw.kind == .num, .raw_offset = if (self.dict.raw_numeric) 0 else levels.key_bytes };
        _ = try order.executeRows(self.budget, self.io, schema, reader.rows.scan.source.count(), &input, &fold, .{ .keys = self.keyOrder() });
        try levels.spool.finishWrites();
        self.count = levels.spool.rows;
        const natural = if (self.dict.raw_numeric) o.ordering == .internal or o.ordering == .formatted else o.ordering == .formatted and !o.membership.truncate;
        if (natural or self.count < 2) return levels.indexSorted(self.budget);

        const rep: usize = schema.len - 3;
        const first: SortKey = .{ .col = rep + 2 };
        const internal: SortKey = .{ .col = rep };
        const shell = o.ordering == .freq and o.ties == .shell_formatted;
        const keys: []const SortKey = switch (if (shell) classes.Order.formatted else o.ordering) {
            .data => &.{first},
            .internal => &.{ internal, first },
            .freq => &.{ .{ .col = rep + 1, .desc = true }, internal, first },
            .formatted => &.{ .{ .col = 0 }, first },
        };
        if (!shell or (o.membership.truncate and !self.dict.raw_numeric)) {
            var sorted = work.Spool{};
            try sorted.init(self.budget, self.io, levels.spool.width);
            defer sorted.deinit();
            var rows = work.SpoolRows{ .spool = &levels.spool };
            var writer = Writer{ .out = &sorted };
            _ = try order.executeRows(self.budget, self.io, schema, self.count, &rows, &writer, .{ .keys = keys });
            try sorted.finishWrites();
            std.mem.swap(work.Spool, &levels.spool, &sorted);
        }
        levels.stride = @max(1, 4096 / levels.spool.width);
        if (shell) try self.shellOrder();

        // Build a compact key -> display rank index using sequential writes.
        const n = self.nkeys();
        @memcpy(self.rank_schema[0..n], schema[0..n]);
        self.rank_schema[n] = num("rank");
        const mapping = self.rank_schema[0 .. n + 1];
        self.ranks = try Index.init(self.budget, self.io, mapping, n, self.count);
        const buf = try self.budget.allocator().alloc(u8, levels.spool.width);
        defer self.budget.allocator().free(buf);
        var pairs = RankRows{ .rows = .{ .spool = &levels.spool }, .buf = buf };
        _ = try order.executeRows(self.budget, self.io, mapping, self.count, &pairs, &self.ranks.?, .{ .keys = self.keyOrder() });
        try self.ranks.?.spool.finishWrites();
    }

    /// A compact permutation often still fits after the dictionary spills.
    /// In that case reorder once, without writing a file for every Shell gap.
    fn compactShell(self: *Store) !bool {
        const Count = struct { frequency: f64 };
        const free = self.budget.limit - self.budget.used;
        if (self.count > free / 3 / (@sizeOf(usize) + @sizeOf(Count))) return false;
        const a = self.budget.allocator();
        const positions = try a.alloc(usize, self.count);
        defer a.free(positions);
        const counts = try a.alloc(Count, self.count);
        defer a.free(counts);
        const levels = &self.levels.?;
        for (positions, counts, 0..) |*pos, *count, i| {
            pos.* = i;
            const raw = try levels.row(i);
            count.* = .{ .frequency = ct.readF64(raw[raw.len - 16 ..]) };
        }
        classes.shellByFrequency(positions, counts);
        var sorted = work.Spool{};
        try sorted.init(self.budget, self.io, levels.spool.width);
        defer sorted.deinit();
        for (positions) |pos| @memcpy(try sorted.reserve(), try levels.row(pos));
        try sorted.finishWrites();
        std.mem.swap(work.Spool, &levels.spool, &sorted);
        levels.page_rows = 0;
        levels.page_first = 0;
        return true;
    }

    /// A gapped insertion pass is a stable descending sort within each
    /// residue class. Carry the previous position to break ties, so each
    /// pass can stream its output instead of swapping records on disk.
    fn shellOrder(self: *Store) !void {
        if (try self.compactShell()) return;
        var schema: [7]ct.ColSpec = undefined;
        const n = self.columns().len;
        schema[0..2].* = .{ num("slot"), num("position") };
        @memcpy(schema[2 .. n + 2], self.columns());
        const spool = &self.levels.?.spool;
        const width = spool.width;
        var gap = self.count / 2;
        while (gap != 0) : (gap /= 2) {
            var sorted = work.Spool{};
            try sorted.init(self.budget, self.io, if (gap == 1) width else width + 16);
            defer sorted.deinit();
            var rows = ShellRows{ .rows = .{ .spool = spool }, .gap = gap };
            var sink = ShellWriter{ .out = &sorted, .gap = gap };
            _ = try order.executeRows(self.budget, self.io, schema[0 .. n + 2], self.count, &rows, &sink, .{
                .keys = &.{ .{ .col = 0 }, .{ .col = n, .desc = true }, .{ .col = 1 } },
            });
            try sorted.finishWrites();
            std.mem.swap(work.Spool, spool, &sorted);
        }
    }
};

const Input = struct {
    reader: *stream.Reader,
    store: *Store,

    pub fn finishIfExhausted(self: *Input) !bool {
        return self.reader.rows.finishIfExhausted();
    }

    pub fn nextRawInto(self: *Input, dst: []u8) !bool {
        const s = self.store;
        while (try self.reader.nextSelected(s.options.policy)) |obs| {
            const f = obs.frequency.num;
            if (f == 0) continue;
            if (!std.math.isFinite(f) or f < 0) return error.ExecError;
            const k = try s.membershipKey(obs.cells[s.options.column]) orelse continue;
            var pos: usize = 0;
            if (!s.dict.raw_numeric) {
                const len = s.schema[0].width;
                if (k.label.len > len) return error.CharacterOverflow;
                ct.writeCharPadded(dst[0..len], k.label);
                ct.writeF64(dst[len..], @floatFromInt(k.label.len));
                pos = len + 8;
            }
            const bytes = dst[pos .. dst.len - 16];
            switch (k.value) {
                .num => |x| ct.writeF64(bytes, x),
                .str => |x| {
                    if (x.len > bytes.len) return error.CharacterOverflow;
                    ct.writeCharPadded(bytes, x);
                },
            }
            if (obs.source_number - 1 > 1 << 53) return error.Overflow;
            ct.writeF64(dst[dst.len - 16 ..], f);
            ct.writeF64(dst[dst.len - 8 ..], @floatFromInt(obs.source_number - 1));
            return true;
        }
        return false;
    }
};

const Fold = struct {
    index: *Index,
    numeric: bool,
    raw_offset: usize,
    last: ?[]u8 = null,

    pub fn appendRawRow(self: *Fold, row: []const u8) !void {
        const n = self.index.key_bytes;
        const end = row.len - 16;
        if (self.last) |prev| {
            const equal = if (self.raw_offset == 0)
                ct.cmpNumF64(ct.readF64(prev), ct.readF64(row)) == .eq
            else
                std.mem.eql(u8, prev[0..n], row[0..n]);
            if (equal) {
                const total = ct.readF64(prev[end..]) + ct.readF64(row[end..]);
                if (!std.math.isFinite(total)) return error.ExecError;
                ct.writeF64(prev[end..], total);
                const x = row[self.raw_offset..end];
                const y = prev[self.raw_offset..end];
                const cmp = if (self.numeric) ct.cmpNumF64(ct.readF64(x), ct.readF64(y)) else ct.cmpCharBytes(x, y, false);
                if (cmp == .lt) @memcpy(y, x);
                return;
            }
        }
        // The last record remains writable until the next reservation.
        self.last = try self.index.spool.reserve();
        @memcpy(self.last.?, row);
    }
};

const Writer = struct {
    out: *work.Spool,
    pub fn appendRawRow(self: *Writer, row: []const u8) !void {
        @memcpy(try self.out.reserve(), row);
    }
};

const RankRows = struct {
    rows: work.SpoolRows,
    buf: []u8,

    pub fn finishIfExhausted(self: *RankRows) !bool {
        return self.rows.finishIfExhausted();
    }

    pub fn nextRawInto(self: *RankRows, dst: []u8) !bool {
        const rank = self.rows.cursor;
        if (!try self.rows.nextRawInto(self.buf)) return false;
        const n = dst.len - 8;
        @memcpy(dst[0..n], self.buf[0..n]);
        ct.writeF64(dst[n..], @floatFromInt(rank));
        return true;
    }
};

const ShellRows = struct {
    rows: work.SpoolRows,
    gap: usize,

    pub fn finishIfExhausted(self: *ShellRows) !bool {
        return self.rows.finishIfExhausted();
    }

    pub fn nextRawInto(self: *ShellRows, dst: []u8) !bool {
        var position = self.rows.cursor;
        if (self.rows.spool.width == dst.len) {
            if (!try self.rows.nextRawInto(dst)) return false;
            position = @intFromFloat(ct.readF64(dst[8..]));
        } else if (!try self.rows.nextRawInto(dst[16..])) return false;
        ct.writeF64(dst, @floatFromInt(position % self.gap));
        ct.writeF64(dst[8..], @floatFromInt(position));
        return true;
    }
};

const ShellWriter = struct {
    out: *work.Spool,
    gap: usize,
    slot: usize = 0,
    offset: usize = 0,

    pub fn appendRawRow(self: *ShellWriter, row: []const u8) !void {
        const buf = try self.out.reserve();
        if (self.gap == 1) {
            @memcpy(buf, row[16..]);
            return;
        }
        const slot: usize = @intFromFloat(ct.readF64(row));
        if (self.slot != slot) {
            self.slot = slot;
            self.offset = 0;
        }
        @memcpy(buf, row);
        ct.writeF64(buf[8..], @floatFromInt(slot + self.offset));
        self.offset += self.gap;
    }
};
