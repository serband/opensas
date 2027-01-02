//! Disk-to-disk PROC SORT for an unloaded `.sas7bdat` member under MEMSIZE.
//!
//! The pipeline is: streaming page decode -> sorted runs -> external merge
//! sort -> streaming page encode. No full Dataset or full file image is built.
//! The caller supplies the already-resolved input/output paths, the input and
//! output column projections, and the output metadata (after OUT= options).

const std = @import("std");
const sas7bdat = @import("../sas7bdat.zig");
const xport = @import("../xport.zig");
const Dataset = @import("../dataset.zig").Dataset;
const Value = @import("../value.zig").Value;
const bp_mod = @import("buffer_pool.zig");
const ct_mod = @import("column_table.zig");
const sort_mod = @import("external_sort.zig");

const batch = @import("batch.zig");
const destination = @import("output.zig");
const order = @import("order.zig");
const Budget = @import("budget.zig").Budget;
const ColSpec = ct_mod.ColSpec;

pub const Key = sort_mod.SortKey;

pub const InputFormat = enum { sas7bdat, xpt };

pub const Plan = struct {
    range: @import("../io.zig").ObservationRange = .{},
    input_path: []const u8,
    output_path: []const u8,
    pending: ?*destination.Pending = null,
    spool: ?*@import("work.zig").Spool = null,
    input_projection: []const usize,
    output_projection: []const usize,
    output_meta: *const Dataset,
    keys: []const Key,
    linguistic: bool = false,
    nodupkey: bool = false,
    noduprec: bool = false,
    parallel: bool = false,
    memory_limit: usize,
    input_format: InputFormat = .sas7bdat,
};

pub const Result = struct {
    batches: usize = 0,
    rows_out: usize = 0,
    rows_in: usize = 0,
    runs_created: usize = 0,
    parallel_runs: usize = 0,
    worker_bytes: usize = 0,
    merge_passes: usize = 0,
    duplicates_dropped: usize = 0,
    pool_stats: bp_mod.Stats = .{},
};

pub const Reader = union(enum) {
    work: *const Dataset,
    sas7bdat: sas7bdat.StreamReader,
    xpt: xport.StreamReader,

    pub fn open(a: std.mem.Allocator, io: std.Io, format: InputFormat, path: []const u8, name: []const u8) !Reader {
        return switch (format) {
            .sas7bdat => .{ .sas7bdat = try sas7bdat.StreamReader.open(a, io, path, name) },
            .xpt => .{ .xpt = try xport.StreamReader.open(a, io, path, name) },
        };
    }

    pub fn dataset(self: *Reader) *const Dataset {
        return switch (self.*) {
            .sas7bdat => |*r| r.dataset(),
            .xpt => |*r| r.dataset,
            .work => |ds| ds,
        };
    }

    fn source(self: *Reader) batch.Source {
        return switch (self.*) {
            .sas7bdat => |*r| .{ .native = r },
            .xpt => |*r| .{ .xpt = r },
            .work => |ds| .{ .work = ds },
        };
    }

    pub fn deinit(self: *Reader) void {
        switch (self.*) {
            .work => {},
            inline else => |*r| r.deinit(),
        }
    }
};

fn checkedAdd(a: usize, b: usize) !usize {
    return std.math.add(usize, a, b) catch error.MemoryBudgetTooSmall;
}

fn rowsEqual(schema: []const ColSpec, offsets: []const usize, a: []const u8, b: []const u8) bool {
    for (schema, 0..) |c, i| {
        const sa = a[offsets[i]..][0..c.width];
        const sb = b[offsets[i]..][0..c.width];
        const ord = switch (c.kind) {
            .num => ct_mod.cmpNumF64(ct_mod.readF64(sa), ct_mod.readF64(sb)),
            .char => ct_mod.cmpCharBytes(sa, sb, false),
        };
        if (ord != .eq) return false;
    }
    return true;
}

/// Apply NODUPREC to the full input row before projecting the output.
const FileOutput = struct {
    writer: *destination.Writer,
    schema: []const ColSpec,
    offsets: []const usize,
    projection: []const usize,
    projected: []u8,
    previous: []u8,
    count: usize = 0,

    pub fn appendRawRow(self: *FileOutput, row: []const u8) !void {
        if (self.previous.len != 0) {
            if (self.count > 0 and rowsEqual(self.schema, self.offsets, self.previous, row)) return;
            @memcpy(self.previous, row);
        }
        var off: usize = 0;
        for (self.projection) |i| {
            const width = self.schema[i].width;
            @memcpy(self.projected[off..][0..width], row[self.offsets[i]..][0..width]);
            off += width;
        }
        try self.writer.writeRawRow(self.projected);
        self.count += 1;
    }
};

/// Stream a disk-backed `.sas7bdat` to a new `.sas7bdat`. Existing destination
/// files are replaced atomically only after the sorted output is complete.
pub fn run(allocator: std.mem.Allocator, io: std.Io, plan: Plan) !Result {
    var budget = Budget{ .parent = allocator, .limit = plan.memory_limit };
    var reader = try Reader.open(budget.allocator(), io, plan.input_format, plan.input_path, "stream.input");
    defer reader.deinit();
    return execute(&budget, io, &reader, plan);
}

/// The CLI binds metadata and runs the sort against the same open file.
pub fn execute(budget: *Budget, io: std.Io, reader: *Reader, plan: Plan) !Result {
    if (plan.input_projection.len == 0 or plan.output_meta.columns.items.len == 0) return error.SchemaMismatch;
    if (plan.output_meta.rows.items.len != 0) return error.SchemaMismatch;
    const allocator = budget.allocator();
    const ncols = plan.input_projection.len;
    const source = reader.source();
    const schema = try batch.fileSchema(allocator, source, plan.input_projection);
    defer allocator.free(schema);
    const row_bytes = try ct_mod.rowByteWidth(schema);

    var out_raw_bytes: usize = 0;
    for (plan.output_projection) |view_idx| {
        if (view_idx >= ncols) return error.SchemaMismatch;
        out_raw_bytes = try checkedAdd(out_raw_bytes, schema[view_idx].width);
    }
    if (plan.output_meta.columns.items.len != plan.output_projection.len) return error.SchemaMismatch;
    for (plan.output_meta.columns.items, plan.output_projection) |oc, view_idx| {
        const sc = schema[view_idx];
        if ((oc.type == .char) != (sc.kind == .char)) return error.SchemaMismatch;
        if (oc.type == .char) {
            const w = @max(oc.len orelse 0, 1);
            if (w != sc.width) return error.SchemaMismatch;
        }
    }

    const target: destination.Target = if (plan.spool) |s| .{ .work = s } else .{ .native = .{ .path = plan.output_path, .pending = plan.pending } };
    var writer = try destination.Writer.open(budget, io, target, plan.output_meta);
    defer writer.deinit(io);
    if (writer.width != out_raw_bytes) return error.SchemaMismatch;

    var scan = try batch.Scan.open(budget, source, .{ .columns = plan.input_projection, .schema = schema, .preserve_padding = true }, .all, 1024);
    defer scan.batch.deinit();
    scan.range = plan.range;
    const offsets = try allocator.alloc(usize, ncols);
    defer allocator.free(offsets);
    var offset: usize = 0;
    for (schema, offsets) |col, *pos| {
        pos.* = offset;
        offset += col.width;
    }
    const projected = try allocator.alloc(u8, out_raw_bytes);
    defer allocator.free(projected);
    const previous = try allocator.alloc(u8, if (plan.noduprec) row_bytes else 0);
    defer allocator.free(previous);
    var output = FileOutput{
        .writer = &writer,
        .schema = schema,
        .offsets = offsets,
        .projection = plan.output_projection,
        .projected = projected,
        .previous = previous,
    };
    const sorted = try order.execute(budget, io, &scan, &output, .{
        .keys = plan.keys,
        .linguistic = plan.linguistic,
        .nodupkey = plan.nodupkey and !plan.noduprec,
        .parallel = plan.parallel,
    });
    const stats = sorted.stats;
    // Windows requires closing the input before an in-place replacement.
    switch (reader.*) {
        .work => {},
        inline else => |*r| r.closeFile(io),
    }
    try writer.finish(true);
    return .{
        .batches = scan.batches,
        .rows_in = stats.rows_in,
        .rows_out = output.count,
        .runs_created = stats.runs_created,
        .parallel_runs = stats.parallel_runs,
        .worker_bytes = stats.worker_bytes,
        .merge_passes = stats.merge_passes,
        .duplicates_dropped = stats.rows_in - output.count,
        .pool_stats = sorted.pool,
    };
}

fn schemaOnly(a: std.mem.Allocator, src: *const Dataset, name: []const u8) !*Dataset {
    const ds = try a.create(Dataset);
    ds.* = Dataset.init(a, try a.dupe(u8, name));
    ds.label = if (src.label) |l| try a.dupe(u8, l) else null;
    ds.ds_type = if (src.ds_type) |t| try a.dupe(u8, t) else null;
    ds.crdate = src.crdate;
    ds.modate = src.modate;
    for (src.columns.items) |c| {
        const idx = try ds.addColumn(c.name, c.type);
        ds.columns.items[idx].format = if (c.format) |f| try a.dupe(u8, f) else null;
        ds.columns.items[idx].informat = if (c.informat) |f| try a.dupe(u8, f) else null;
        ds.columns.items[idx].label = if (c.label) |l| try a.dupe(u8, l) else null;
        ds.columns.items[idx].len = c.len;
    }
    return ds;
}

test "stream_sort reads, sorts, and writes a disk sas7bdat without a Dataset" {
    const t = std.testing;
    const alloc = t.allocator;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const src = try a.create(Dataset);
    src.* = Dataset.init(a, "work.src");
    src.label = "Disk sort";
    src.crdate = 2113284372.75;
    src.modate = 2113284372.75;
    _ = try src.addColumn("id", .num);
    _ = try src.addColumn("grp", .char);
    _ = try src.addColumn("val", .num);
    src.setLen("grp", 6);
    src.setLabel("grp", "Group");
    src.setFormat("val", "BEST8.2");
    for (0..300) |i| {
        try src.appendRow(&.{
            .{ .num = @floatFromInt(300 - i) },
            .{ .str = if (i % 3 == 0) "alpha" else if (i % 3 == 1) "beta" else "gamma" },
            .{ .num = @floatFromInt(i % 7) },
        });
    }
    const input_bytes = try sas7bdat.writeWithOptions(a, src, .{});

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "in.sas7bdat", .data = input_bytes });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);
    const input_path = try std.fs.path.join(alloc, &.{ dir_path, "in.sas7bdat" });
    defer alloc.free(input_path);
    const output_path = try std.fs.path.join(alloc, &.{ dir_path, "out.sas7bdat" });
    defer alloc.free(output_path);

    const meta = try schemaOnly(a, src, "out");
    const input_proj = [_]usize{ 0, 1, 2 };
    const output_proj = [_]usize{ 0, 1, 2 };
    const keys = [_]Key{ .{ .col = 0, .desc = true }, .{ .col = 2, .desc = false } };
    const res = try run(alloc, io, .{
        .input_path = input_path,
        .output_path = output_path,
        .input_projection = &input_proj,
        .output_projection = &output_proj,
        .output_meta = meta,
        .keys = &keys,
        .memory_limit = 2 * 1024 * 1024,
    });
    try t.expectEqual(@as(usize, 300), res.rows_out);
    // A single run needs no input or output staging blocks.
    try t.expectEqual(0, res.pool_stats.blocks_allocated);
    try t.expectEqual(0, res.pool_stats.bytes_written_disk);

    const bytes = try tmp.dir.readFileAlloc(io, "out.sas7bdat", a, .limited(8 * 1024 * 1024));
    const out = try sas7bdat.read(a, bytes, "stream.out");
    try t.expectEqual(@as(usize, 300), out.rowCount());
    for (out.rows.items, 0..) |row, i| {
        try t.expectEqual(@as(f64, @floatFromInt(300 - i)), row[0].num);
    }
    try t.expectEqualStrings("Disk sort", out.label.?);
    try t.expectEqualStrings("Group", out.columns.items[1].label.?);
    try t.expectEqualStrings("BEST8.2", out.columns.items[2].format.?);

    const dedup_path = try std.fs.path.join(alloc, &.{ dir_path, "dedup.sas7bdat" });
    defer alloc.free(dedup_path);
    const dedup_keys = [_]Key{.{ .col = 2 }};
    const dedup_res = try run(alloc, io, .{
        .input_path = input_path,
        .output_path = dedup_path,
        .input_projection = &input_proj,
        .output_projection = &output_proj,
        .output_meta = meta,
        .keys = &dedup_keys,
        .nodupkey = true,
        .memory_limit = 2 * 1024 * 1024,
    });
    try t.expectEqual(@as(usize, 7), dedup_res.rows_out);
    const dedup_bytes = try tmp.dir.readFileAlloc(io, "dedup.sas7bdat", a, .limited(8 * 1024 * 1024));
    const dedup_ds = try sas7bdat.read(a, dedup_bytes, "stream.dedup");
    try t.expectEqual(@as(usize, 7), dedup_ds.rowCount());
}

test "stream_sort applies NODUPREC to full rows after sorting" {
    const t = std.testing;
    const alloc = t.allocator;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try a.create(Dataset);
    src.* = Dataset.init(a, "work.dups");
    src.crdate = 2113284372.75;
    src.modate = 2113284372.75;
    _ = try src.addColumn("x", .num);
    _ = try src.addColumn("y", .char);
    src.setLen("y", 4);
    const rows = [_][2]Value{
        .{ .{ .num = 2 }, .{ .str = "a" } },
        .{ .{ .num = 1 }, .{ .str = "a" } },
        .{ .{ .num = 1 }, .{ .str = "a" } },
        .{ .{ .num = 1 }, .{ .str = "b" } },
        .{ .{ .num = 2 }, .{ .str = "a" } },
    };
    for (rows) |r| try src.appendRow(&r);
    const input_bytes = try sas7bdat.writeWithOptions(a, src, .{});
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "in.sas7bdat", .data = input_bytes });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);
    const input_path = try std.fs.path.join(alloc, &.{ dir_path, "in.sas7bdat" });
    defer alloc.free(input_path);
    const output_path = try std.fs.path.join(alloc, &.{ dir_path, "out.sas7bdat" });
    defer alloc.free(output_path);
    const meta = try schemaOnly(a, src, "out");
    const input_proj = [_]usize{ 0, 1 };
    const output_proj = [_]usize{ 0, 1 };
    const keys = [_]Key{ .{ .col = 0 }, .{ .col = 1 } };
    const res = try run(alloc, io, .{
        .input_path = input_path,
        .output_path = output_path,
        .input_projection = &input_proj,
        .output_projection = &output_proj,
        .output_meta = meta,
        .keys = &keys,
        .noduprec = true,
        .memory_limit = 2 * 1024 * 1024,
    });
    try t.expectEqual(@as(usize, 3), res.rows_out);
    const bytes = try tmp.dir.readFileAlloc(io, "out.sas7bdat", a, .limited(8 * 1024 * 1024));
    const out = try sas7bdat.read(a, bytes, "stream.out");
    try t.expectEqual(@as(usize, 3), out.rowCount());
}

const CountingState = struct {
    parent: std.mem.Allocator,
    bytes: usize = 0,
    peak: usize = 0,

    fn adjust(self: *CountingState, new_bytes: usize) void {
        self.bytes = new_bytes;
        if (new_bytes > self.peak) self.peak = new_bytes;
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingState = @ptrCast(@alignCast(ctx));
        const p = self.parent.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.adjust(self.bytes + len);
        return p;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingState = @ptrCast(@alignCast(ctx));
        if (!self.parent.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.adjust(if (new_len >= memory.len) self.bytes + (new_len - memory.len) else self.bytes -| (memory.len - new_len));
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingState = @ptrCast(@alignCast(ctx));
        const p = self.parent.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.adjust(if (new_len >= memory.len) self.bytes + (new_len - memory.len) else self.bytes -| (memory.len - new_len));
        return p;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingState = @ptrCast(@alignCast(ctx));
        self.bytes -|= memory.len;
        self.parent.rawFree(memory, alignment, ret_addr);
    }
};

test "stream_sort keeps peak heap bounded on a file far larger than MEMSIZE" {
    const t = std.testing;
    const alloc = t.allocator;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const meta = try a.create(Dataset);
    meta.* = Dataset.init(a, "big");
    meta.label = "Big stream";
    meta.crdate = 2113284372.75;
    meta.modate = 2113284372.75;
    const numeric_names = [_][]const u8{ "id", "key", "v1", "v2", "v3", "v4", "v5", "v6" };
    for (numeric_names) |name| _ = try meta.addColumn(name, .num);
    _ = try meta.addColumn("grp", .char);
    _ = try meta.addColumn("note", .char);
    meta.setLen("grp", 8);
    meta.setLen("note", 8);
    meta.setLabel("key", "Sort key");
    meta.setFormat("v1", "BEST8.2");

    const nrows: usize = 220_000;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);
    const input_path = try std.fs.path.join(alloc, &.{ dir_path, "big.sas7bdat" });
    defer alloc.free(input_path);
    const output_path = try std.fs.path.join(alloc, &.{ dir_path, "bigout.sas7bdat" });
    defer alloc.free(output_path);

    // Stream-generate the input without ever holding the file or a Dataset.
    var gen = try sas7bdat.StreamWriter.prepare(alloc, meta);
    defer gen.deinit(io);
    try gen.openAtomic(io, input_path);
    const raw = try alloc.alloc(u8, 80);
    defer alloc.free(raw);
    for (0..nrows) |i| {
        const nums = [8]f64{
            @floatFromInt(i),
            @floatFromInt(i % 1000),
            @floatFromInt(i % 3),
            @floatFromInt(i % 5),
            @floatFromInt(i % 7),
            @floatFromInt(i % 11),
            @floatFromInt(i % 13),
            @floatFromInt(i % 17),
        };
        for (nums, 0..) |x, ci| std.mem.writeInt(u64, raw[ci * 8 ..][0..8], @bitCast(x), .little);
        @memset(raw[64..80], ' ');
        _ = std.fmt.bufPrint(raw[64..72], "g{d:0>6}", .{i % 1000}) catch unreachable;
        _ = std.fmt.bufPrint(raw[72..80], "n{d:0>6}", .{i % 100}) catch unreachable;
        try gen.writeRawRow(raw);
    }
    try gen.finish();

    const f = try tmp.dir.openFile(io, "big.sas7bdat", .{});
    const file_size = (try f.stat(io)).size;
    f.close(io);
    try t.expect(file_size > 16 * 1024 * 1024);

    const input_proj = [_]usize{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    const output_proj = [_]usize{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    const keys = [_]Key{.{ .col = 1 }};
    var state = CountingState{ .parent = alloc };
    const counting = std.mem.Allocator{
        .ptr = &state,
        .vtable = &.{
            .alloc = CountingState.allocFn,
            .resize = CountingState.resizeFn,
            .remap = CountingState.remapFn,
            .free = CountingState.freeFn,
        },
    };
    const res = try run(counting, io, .{
        .input_path = input_path,
        .output_path = output_path,
        .input_projection = &input_proj,
        .output_projection = &output_proj,
        .output_meta = meta,
        .keys = &keys,
        .memory_limit = 2 * 1024 * 1024,
    });
    try t.expectEqual(nrows, res.rows_out);
    try t.expectEqual(nrows, res.rows_in);
    try t.expect(res.merge_passes > 0);
    try t.expect(res.pool_stats.bytes_written_disk > 0);
    try t.expect(res.pool_stats.peak_resident_bytes <= 2 * 1024 * 1024);
    try t.expectEqual(@as(usize, 0), state.bytes);
    try t.expect(state.peak <= 2 * 1024 * 1024);
    try t.expectEqual((nrows + 1023) / 1024, res.batches);
    try t.expect(state.peak < file_size / 4);

    var sr = try sas7bdat.StreamReader.open(alloc, io, output_path, "work.bigout");
    defer sr.deinit();
    const values = try alloc.alloc(@import("../value.zig").Value, 10);
    defer alloc.free(values);
    var count: usize = 0;
    var prev_key: f64 = -1;
    var prev_id: f64 = -1;
    while (try sr.nextRow(values)) : (count += 1) {
        const id = values[0].num;
        const key = values[1].num;
        if (count > 0) {
            try t.expect(prev_key <= key);
            if (prev_key == key) try t.expect(prev_id < id);
        }
        prev_key = key;
        prev_id = id;
    }
    try t.expectEqual(nrows, count);
    try t.expectEqualStrings("Big stream", sr.dataset().label.?);
    const sds = sr.dataset();
    try t.expectEqualStrings("Sort key", sds.columns.items[sds.indexOf("key").?].label.?);
}

test "XPORT lookahead keeps the next run's first row and ignores final padding" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ds = Dataset.init(a, "small");
    _ = try ds.addColumn("x", .num);
    for ([_]f64{ 8, 3, 3, 1 }) |x| try ds.appendRow(&.{.{ .num = x }});
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "small.xpt", .data = try xport.write(a, &ds) });
    const path = try tmp.dir.realPathFileAlloc(t.io, "small.xpt", a);
    for ([_]usize{ 24, 48 }) |budget| {
        var src = try xport.StreamReader.open(t.allocator, t.io, path, "small");
        defer src.deinit();
        const schema = [_]ColSpec{ColSpec.num("x")};
        var scan = try batch.Scan.init(t.allocator, .{ .xpt = &src }, .{ .columns = &.{0}, .schema = &schema }, .all, 3);
        defer scan.batch.deinit();
        var input = batch.Rows{ .scan = &scan };
        var pool = try bp_mod.BufferPool.init(t.allocator, null, null, 65536, 4096);
        defer pool.deinit();
        var sorted = try ct_mod.ColumnTable.init(t.allocator, &pool, &schema);
        defer sorted.deinit();
        var writer = try sorted.writer();
        defer writer.finish();
        const stats = try sort_mod.sortRows(t.allocator, &pool, &schema, &input, &writer, .{
            .keys = &.{.{ .col = 0 }},
            .nodupkey = true,
            .total_memory_budget = 65536,
            .run_memory_budget = budget,
        });
        try t.expectEqual(2, scan.batches);
        try t.expectEqual(4, stats.rows_in);
        try t.expectEqual(3, stats.rows_out);
        try t.expectEqual(1, stats.duplicates_dropped);
        try t.expectEqual(budget == 24, stats.merge_passes > 0);
    }
}
