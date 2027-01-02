//! Stable ordering for scans. The final merge writes directly to the next
//! operator, whether that is a SAS writer, a WORK table or a group reducer.
const std = @import("std");
const batch = @import("batch.zig");
const sort = @import("external_sort.zig");
const bp = @import("buffer_pool.zig");
const ct = @import("column_table.zig");
const Budget = @import("budget.zig").Budget;

pub const Options = struct {
    keys: []const sort.SortKey,
    nodupkey: bool = false,
    parallel: bool = false,
    linguistic: bool = false,
    block_size: usize = 65536,
};

pub const Result = struct { stats: sort.SortStats, pool: bp.Stats };

pub fn execute(budget: *Budget, io: ?std.Io, scan: *batch.Scan, sink: anytype, opts: Options) !Result {
    var input = batch.Rows{ .scan = scan };
    const result = try executeRows(budget, io, scan.batch.projection.schema, scan.source.count(), &input, sink, opts);
    if (result.stats.rows_in != scan.selected) return error.IncompleteRead;
    return result;
}

/// The input can be a scan or a pipeline of filters, projections and joins.
/// A known upper bound avoids allocating a large run for a small query.
pub fn executeRows(budget: *Budget, io: ?std.Io, schema: []const ct.ColSpec, count: ?usize, input: anytype, sink: anytype, opts: Options) !Result {
    for (opts.keys) |k| if (k.col >= schema.len) return error.SchemaMismatch;
    const width = try ct.rowByteWidth(schema);
    // A packed run avoids a partly empty block per column per run. Keep
    // very wide records columnar so a single block need only fit one cell.
    var pack = width <= 4096;
    var widest: usize = 1;
    for (schema) |c| widest = @max(widest, c.width);
    const a = budget.allocator();
    const workspace = (budget.limit - budget.used) / 4 * 3;
    const preferred = @min(opts.block_size, @max(4096, workspace / 12));
    const block = sort.chooseBlockSize(workspace, preferred, if (pack) 1 else schema.len, if (pack) width else widest, width) catch |err| blk: {
        // Many narrow columns can need more pinned blocks than the
        // entire budget. Try one packed record per block before reading.
        if (pack or io == null or schema.len < 2) return err;
        pack = true;
        break :blk try sort.chooseBlockSize(workspace, preferred, 1, width, width);
    };
    // IO-free interpreter tests and WASM emulate disk slots in memory.
    // This backing is outside the resident block cap, as in the old bridge.
    var pool = try bp.BufferPool.initAuto(if (io == null) budget.parent else a, io, workspace, block);
    defer pool.deinit();
    // A high MEMSIZE is a ceiling. A small input only needs one run sized
    // for its known rows. The index array addresses each row with a u32.
    const records = @min(std.math.maxInt(u32), @max(1, count orelse std.math.maxInt(u32)));
    const run_bytes = records *| (width +| @sizeOf(u32));
    const stats = try sort.sortRows(a, &pool, schema, input, sink, .{
        .keys = opts.keys,
        .linguistic = opts.linguistic,
        .nodupkey = opts.nodupkey,
        .total_memory_budget = workspace,
        .run_memory_budget = @min(workspace / 2, run_bytes),
        .packed_runs = pack,
        .sequential_runs = pack and io != null,
        .worker_budget = if (opts.parallel and pack and io != null) budget else null,
    });
    return .{ .stats = stats, .pool = pool.getStats() };
}

test "packed file runs preserve input order across uneven multi-pass merges in a fixed budget" {
    const t = std.testing;
    const Input = struct {
        i: usize = 0,

        pub fn finishIfExhausted(self: *@This()) !bool {
            return self.i == 32771;
        }

        pub fn nextRawInto(self: *@This(), dst: []u8) !bool {
            if (try self.finishIfExhausted()) return false;
            ct.writeF64(dst, @floatFromInt(self.i % 97));
            ct.writeF64(dst[8..], @floatFromInt(self.i));
            self.i += 1;
            return true;
        }
    };
    const Output = struct {
        key: usize = 0,
        id: usize = 0,

        pub fn appendRawRow(self: *@This(), row: []const u8) !void {
            try t.expectEqual(@as(f64, @floatFromInt(self.key)), ct.readF64(row));
            try t.expectEqual(@as(f64, @floatFromInt(self.id)), ct.readF64(row[8..]));
            self.id += 97;
            if (self.id >= 32771) {
                self.key += 1;
                self.id = self.key;
            }
        }
    };
    var budget = Budget{ .parent = t.allocator, .limit = 64 * 1024 };
    var input = Input{};
    var output = Output{};
    const result = try executeRows(&budget, t.io, &.{ ct.ColSpec.num("key"), ct.ColSpec.num("id") }, null, &input, &output, .{ .keys = &.{.{ .col = 0 }} });
    try t.expectEqual(97, output.key);
    try t.expectEqual(32771, result.stats.rows_out);
    try t.expect(result.stats.merge_passes >= 2 and result.pool.bytes_written_disk > 0);
    try t.expectEqual(result.pool.bytes_written_disk, result.pool.bytes_read_disk);
    try t.expectEqual(0, budget.used);
    try t.expect(budget.peak <= budget.limit);
}
