//! Disk-to-disk PROC SORT for an unloaded `.sas7bdat` member under MEMSIZE.
//!
//! The pipeline is: streaming page decode -> ColumnTable -> external merge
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

const BufferPool = bp_mod.BufferPool;
const ColumnTable = ct_mod.ColumnTable;
const ColSpec = ct_mod.ColSpec;

pub const Key = struct {
    col: usize,
    desc: bool = false,
};

pub const InputFormat = enum { sas7bdat, xpt };

pub const Plan = struct {
    input_path: []const u8,
    output_path: []const u8,
    input_projection: []const usize,
    output_projection: []const usize,
    output_meta: *const Dataset,
    keys: []const Key,
    linguistic: bool = false,
    nodupkey: bool = false,
    noduprec: bool = false,
    memory_limit: usize,
    input_format: InputFormat = .sas7bdat,
};

pub const Result = struct {
    rows_out: usize = 0,
    rows_in: usize = 0,
    runs_created: usize = 0,
    merge_passes: usize = 0,
    duplicates_dropped: usize = 0,
};

const Source = union(enum) {
    sas: sas7bdat.StreamReader,
    xpt: xport.StreamReader,

    const ColInfo = struct {
        name: []const u8,
        is_char: bool,
        raw_width: usize,
    };

    fn pageSize(self: *const Source) usize {
        return switch (self.*) {
            .sas => |r| r.pageSize(),
            .xpt => |r| r.pageSize(),
        };
    }
    fn setProjection(self: *Source, proj: ?[]const usize) !void {
        switch (self.*) {
            .sas => return self.sas.setProjection(proj),
            .xpt => return self.xpt.setProjection(proj),
        }
    }
    fn sourceColumnCount(self: *const Source) usize {
        return switch (self.*) {
            .sas => |r| r.sourceColumnCount(),
            .xpt => |r| r.sourceColumnCount(),
        };
    }
    fn sourceColumn(self: *const Source, i: usize) ColInfo {
        return switch (self.*) {
            .sas => |r| blk: {
                const c = r.sourceColumn(i);
                break :blk .{ .name = c.name, .is_char = c.is_char, .raw_width = c.raw_width };
            },
            .xpt => |r| blk: {
                const c = r.sourceColumn(i);
                break :blk .{ .name = c.name, .is_char = c.is_char, .raw_width = c.raw_width };
            },
        };
    }
    fn projectedRawRowBytes(self: *const Source) usize {
        return switch (self.*) {
            .sas => |r| r.projectedRawRowBytes(),
            .xpt => |r| r.projectedRawRowBytes(),
        };
    }
    fn nextRawRow(self: *Source, dst: []u8) !bool {
        switch (self.*) {
            .sas => return self.sas.nextRawRow(dst),
            .xpt => return self.xpt.nextRawRow(dst),
        }
    }
    fn closeFile(self: *Source, io: std.Io) void {
        switch (self.*) {
            .sas => self.sas.closeFile(io),
            .xpt => self.xpt.closeFile(io),
        }
    }
    fn deinit(self: *Source) void {
        switch (self.*) {
            .sas => self.sas.deinit(),
            .xpt => self.xpt.deinit(),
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

/// Stream a disk-backed `.sas7bdat` to a new `.sas7bdat`. Existing destination
/// files are replaced atomically only after the sorted output is complete.
pub fn run(allocator: std.mem.Allocator, io: std.Io, plan: Plan) !Result {
    if (plan.input_projection.len == 0 or plan.output_meta.columns.items.len == 0) return error.SchemaMismatch;
    if (plan.output_meta.rows.items.len != 0) return error.SchemaMismatch;

    var reader = switch (plan.input_format) {
        .sas7bdat => Source{ .sas = try sas7bdat.StreamReader.open(allocator, io, plan.input_path, "stream.input") },
        .xpt => Source{ .xpt = try xport.StreamReader.open(allocator, io, plan.input_path, "stream.input") },
    };
    defer reader.deinit();
    try reader.setProjection(plan.input_projection);

    const ncols = plan.input_projection.len;
    const schema = try allocator.alloc(ColSpec, ncols);
    defer allocator.free(schema);
    var row_bytes: usize = 0;
    var max_char_width: usize = 1;
    for (plan.input_projection, 0..) |source_idx, i| {
        const info = reader.sourceColumn(source_idx);
        if (info.is_char) {
            schema[i] = ColSpec.char(info.name, info.raw_width);
            max_char_width = @max(max_char_width, info.raw_width);
        } else {
            schema[i] = ColSpec.num(info.name);
        }
        row_bytes = try checkedAdd(row_bytes, schema[i].width);
    }
    if (row_bytes != reader.projectedRawRowBytes()) return error.SchemaMismatch;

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

    var writer = try sas7bdat.StreamWriter.prepare(allocator, plan.output_meta);
    defer writer.deinit(io);
    if (writer.rawRowBytes() != out_raw_bytes) return error.SchemaMismatch;

    // Account for both single-page buffers and both raw-row scratch buffers.
    // The writer's metadata prefix is still live during this check; after
    // openAtomic it is released, so this is conservative but never exceeds
    // MEMSIZE. The engine's own pool/run budget gets the remainder.
    var overhead = try checkedAdd(reader.pageSize(), writer.getPageSize());
    overhead = try checkedAdd(overhead, row_bytes);
    overhead = try checkedAdd(overhead, out_raw_bytes);
    overhead = try checkedAdd(overhead, writer.metadataBufferBytes());
    if (plan.memory_limit <= overhead) return error.MemoryBudgetTooSmall;
    const engine_budget = plan.memory_limit - overhead;

    const min_blocks = @max(@as(usize, 5), @max(ncols * 3, ncols * 2 + 3));
    const min_block = std.mem.alignForward(usize, @max(@as(usize, 4096), max_char_width), 8);
    var block_size = @max(std.mem.alignForward(usize, 64 * 1024, 8), min_block);
    while (block_size > min_block) {
        const need = std.math.mul(usize, min_blocks, block_size) catch std.math.maxInt(usize);
        if (need <= engine_budget) break;
        block_size = @max(min_block, std.mem.alignForward(usize, block_size / 2, 8));
    }
    const min_pool_bytes = std.math.mul(usize, min_blocks, block_size) catch return error.MemoryBudgetTooSmall;
    const run_reserve = std.math.mul(usize, row_bytes +| 4, 3) catch return error.MemoryBudgetTooSmall;
    const required = std.math.add(usize, min_pool_bytes, run_reserve) catch return error.MemoryBudgetTooSmall;
    if (engine_budget < required) return error.MemoryBudgetTooSmall;

    // Creating the atomic temp file here is safe: the existing destination is
    // untouched until finish(), and deinit removes the temp on any error.
    try writer.openAtomic(io, plan.output_path);

    var pool = try BufferPool.initAuto(allocator, io, engine_budget, block_size);
    defer pool.deinit();
    var input = try ColumnTable.init(allocator, &pool, schema);
    defer input.deinit();
    {
        var tw = try input.writer();
        defer tw.finish();
        const raw = try allocator.alloc(u8, row_bytes);
        defer allocator.free(raw);
        while (try reader.nextRawRow(raw)) try tw.appendRawRow(raw);
    }
    // The input handle is no longer needed; closing it lets the final atomic
    // replace work on Windows for in-place SORT while metadata/schema stay live.
    reader.closeFile(io);

    const engine_keys = try allocator.alloc(sort_mod.SortKey, plan.keys.len);
    defer allocator.free(engine_keys);
    for (plan.keys, 0..) |k, i| {
        if (k.col >= ncols) return error.SchemaMismatch;
        engine_keys[i] = .{ .col = k.col, .desc = k.desc };
    }
    const external_dedup = plan.nodupkey and !plan.noduprec;
    const run_budget = @max(@as(usize, 4) * block_size, engine_budget / 2);
    const sorted_res = try sort_mod.externalSort(allocator, &pool, &input, .{
        .keys = engine_keys,
        .linguistic = plan.linguistic,
        .nodupkey = external_dedup,
        .total_memory_budget = engine_budget,
        .run_memory_budget = run_budget,
        .max_merge_fan_in = 16,
    });
    var sorted = sorted_res.table;
    defer sorted.deinit();

    var result = Result{
        .rows_in = sorted_res.stats.rows_in,
        .runs_created = sorted_res.stats.runs_created,
        .merge_passes = sorted_res.stats.merge_passes,
        .duplicates_dropped = sorted_res.stats.duplicates_dropped,
    };

    const full_offsets = try allocator.alloc(usize, ncols);
    defer allocator.free(full_offsets);
    var full_bytes: usize = 0;
    for (schema, 0..) |c, i| {
        full_offsets[i] = full_bytes;
        full_bytes = try checkedAdd(full_bytes, c.width);
    }
    const full_raw = try allocator.alloc(u8, full_bytes);
    defer allocator.free(full_raw);
    const out_raw = try allocator.alloc(u8, out_raw_bytes);
    defer allocator.free(out_raw);
    const prev_raw = try allocator.alloc(u8, full_bytes);
    defer allocator.free(prev_raw);
    var have_prev = false;

    var scan = try sorted.scanner(allocator, null);
    defer scan.deinit();
    while (try scan.nextRawInto(full_raw)) {
        if (plan.noduprec and have_prev and rowsEqual(schema, full_offsets, prev_raw, full_raw)) {
            result.duplicates_dropped += 1;
            continue;
        }
        if (plan.noduprec) {
            @memcpy(prev_raw, full_raw);
            have_prev = true;
        }
        var out_off: usize = 0;
        for (plan.output_projection) |view_idx| {
            const w = schema[view_idx].width;
            @memcpy(out_raw[out_off..][0..w], full_raw[full_offsets[view_idx]..][0..w]);
            out_off += w;
        }
        try writer.writeRawRow(out_raw);
        result.rows_out += 1;
    }
    try writer.finish();
    return result;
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
    try t.expectEqual(@as(usize, 0), state.bytes);
    try t.expect(state.peak < 4 * 1024 * 1024);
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
