//! Test-only I/O interception. Inject one deterministic failure while
//! delegating the real prefix, other operations and cleanup to testing.io.
const std = @import("std");
const sas = @import("sas");
const Io = std.Io;
const t = std.testing;
const work = sas.engine.work;
const resources = sas.engine.resources;
const Dataset = sas.dataset.Dataset;

const Kind = enum { read, stream, positional, sync, rename, link };

const Fault = struct {
    kind: Kind,
    skip: usize = 0,
    suffix: []const u8 = "",
    prefix: usize = 0,
    fired: bool = false,
    retries: usize = 0,

    // Only I/O via this copy of the vtable sees the fault. Keep the
    // original userdata so unrelated operations use the real backend.
    threadlocal var table: Io.VTable = undefined;
    threadlocal var current: Fault = undefined;

    fn arm(config: Fault) Io {
        current = config;
        table = t.io.vtable.*;
        table.operate = operate;
        table.fileWritePositional = write;
        table.fileReadPositional = read;
        table.fileSync = sync;
        table.dirRename = rename;
        table.dirRenamePreserve = link;
        return .{ .vtable = &table, .userdata = t.io.userdata };
    }

    fn hit(kind: Kind) bool {
        if (kind != current.kind) return false;
        if (current.fired) {
            current.retries += 1;
            return false;
        }
        if (current.skip > 0) {
            current.skip -= 1;
            return false;
        }
        return true;
    }

    fn operate(ctx: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
        if (op == .file_write_streaming and hit(.stream)) {
            const w = op.file_write_streaming;
            if (current.prefix == 0) {
                const part = w.data[0][0..3];
                const result = try t.io.vtable.operate(ctx, .{ .file_write_streaming = .{ .file = w.file, .data = &.{part} } });
                current.prefix = result.file_write_streaming catch return result;
                return result;
            }
            current.fired = true;
            return .{ .file_write_streaming = error.NoSpaceLeft };
        }
        return t.io.vtable.operate(ctx, op);
    }

    fn write(ctx: ?*anyopaque, file: Io.File, header: []const u8, data: []const []const u8, splat: usize, off: u64) Io.File.WritePositionalError!usize {
        if (!hit(.positional)) return t.io.vtable.fileWritePositional(ctx, file, header, data, splat, off);
        if (current.prefix == 0) {
            current.prefix = try file.writePositional(t.io, &.{data[0][0..3]}, off);
            return current.prefix;
        }
        current.fired = true;
        return error.Canceled;
    }

    fn read(ctx: ?*anyopaque, file: Io.File, data: []const []u8, off: u64) Io.File.ReadPositionalError!usize {
        if (!hit(.read)) return t.io.vtable.fileReadPositional(ctx, file, data, off);
        if (current.prefix == 0) {
            current.prefix = try file.readPositional(t.io, &.{data[0][0..3]}, off);
            return current.prefix;
        }
        current.fired = true;
        return 0;
    }

    fn sync(ctx: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
        if (!hit(.sync)) return t.io.vtable.fileSync(ctx, file);
        current.fired = true;
        return error.NoSpaceLeft;
    }

    fn rename(ctx: ?*anyopaque, from: Io.Dir, old: []const u8, to: Io.Dir, new: []const u8) Io.Dir.RenameError!void {
        if (std.mem.endsWith(u8, new, current.suffix) and hit(.rename)) {
            current.fired = true;
            return error.AccessDenied;
        }
        return t.io.vtable.dirRename(ctx, from, old, to, new);
    }

    fn link(ctx: ?*anyopaque, from: Io.Dir, old: []const u8, to: Io.Dir, new: []const u8) Io.Dir.RenamePreserveError!void {
        // Restoring an old companion also uses renamePreserve. Only
        // count attempts to install the newly staged file.
        if (std.mem.indexOf(u8, old, ".opensas-") == null and std.mem.endsWith(u8, new, current.suffix) and hit(.link)) {
            current.fired = true;
            return error.AccessDenied;
        }
        return t.io.vtable.dirRenamePreserve(ctx, from, old, to, new);
    }

    fn check() !void {
        try t.expect(current.fired);
        try t.expectEqual(0, current.retries);
        switch (current.kind) {
            .read, .stream, .positional => try t.expectEqual(3, current.prefix),
            else => {},
        }
    }
};

fn expectIds(reader: *sas.sas7bdat.StreamReader, ids: []const f64) !void {
    var row: [1]sas.Value = undefined;
    for (ids) |id| {
        try t.expect(try reader.nextRow(&row));
        try t.expectEqual(id, row[0].num);
    }
    try t.expect(!try reader.nextRow(&row));
}

fn expectFiles(dir: Io.Dir, count: usize) !void {
    var it = dir.iterate();
    var actual: usize = 0;
    while (try it.next(t.io)) |_| actual += 1;
    try t.expectEqual(count, actual);
}

pub fn memberFailures(run: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const prefix = try std.fmt.allocPrint(a, "libname o '{s}'; ", .{dir});
    var out: std.ArrayList(u8) = .empty;
    var log: []const u8 = "";
    const setup = try std.mem.concat(a, u8, &.{
        prefix,
        \\data o.src; label id='Incoming'; id=3;output;id=1;output;run;
        \\data o.dest; label id='Original'; id=77;output;id=42;output;run;
    });
    try t.expectEqual(0, try run(a, &out, setup, &log, t.io));
    const sort = try std.mem.concat(a, u8, &.{ prefix, "options memsize=1m; proc sort data=o.src out=o.dest;by id;run;" });
    const plain = try std.mem.concat(a, u8, &.{ prefix, "data o.dest;label id='Other'; id=99;run;" });
    const no_labels = try std.mem.concat(a, u8, &.{ prefix, "data o.dest; id=99;run;" });
    const in_place = try std.mem.concat(a, u8, &.{ prefix, "options memsize=1m; proc sort data=o.dest; by id;run;" });
    const create = try std.mem.concat(a, u8, &.{ prefix, "options memsize=1m; data o.fresh;set o.src;run;" });
    const group = try std.mem.concat(a, u8, &.{ prefix, "options memsize=256k; data o.dest w o.fresh; set o.src; output; run;" });
    const names = [_][]const u8{ "dest.sas7bdat", "dest.csv", "dest.labels" };
    var saved: [names.len][]const u8 = undefined;
    for (names, &saved) |name, *bytes| bytes.* = try tmp.dir.readFileAlloc(t.io, name, a, .limited(65536));
    const path = try std.fs.path.join(a, &.{ dir, names[0] });
    var held = try sas.sas7bdat.StreamReader.open(t.allocator, t.io, path, "dest");
    defer held.deinit();
    const old = [_]f64{ 77, 42 };
    const Case = struct { job: []const u8, fault: Fault };
    for ([_]Case{
        .{ .job = sort, .fault = .{ .kind = .stream } }, // metadata
        .{ .job = sort, .fault = .{ .kind = .stream, .skip = 1 } }, // data page
        .{ .job = sort, .fault = .{ .kind = .stream, .skip = 2 } }, // labels
        .{ .job = sort, .fault = .{ .kind = .positional } }, // row counts
        .{ .job = sort, .fault = .{ .kind = .sync } },
        .{ .job = sort, .fault = .{ .kind = .sync, .skip = 1 } }, // labels
        .{ .job = sort, .fault = .{ .kind = .link, .suffix = ".labels" } },
        .{ .job = sort, .fault = .{ .kind = .rename, .suffix = ".sas7bdat" } },
        .{ .job = plain, .fault = .{ .kind = .stream, .skip = 1 } }, // CSV
        .{ .job = plain, .fault = .{ .kind = .link, .suffix = ".labels" } },
        .{ .job = plain, .fault = .{ .kind = .link, .suffix = ".csv" } },
        .{ .job = plain, .fault = .{ .kind = .rename, .suffix = ".sas7bdat" } },
        .{ .job = no_labels, .fault = .{ .kind = .rename, .suffix = ".sas7bdat" } },
        .{ .job = in_place, .fault = .{ .kind = .rename, .suffix = ".sas7bdat" } },
        .{ .job = create, .fault = .{ .kind = .link, .suffix = ".sas7bdat" } },
        // The first member has already replaced its old rows and labels.
        // The second must roll it back, including the retired CSV.
        .{ .job = group, .fault = .{ .kind = .link, .suffix = "fresh.labels" } },
        .{ .job = group, .fault = .{ .kind = .link, .suffix = "fresh.sas7bdat" } },
    }) |case| {
        const rc = try run(a, &out, case.job, &log, Fault.arm(case.fault));
        try Fault.check();
        try t.expectEqual(1, rc);
        try t.expectEqual(1, std.mem.count(u8, log, "ERROR"));
        for (names, saved) |name, expected|
            try t.expectEqualSlices(u8, expected, try tmp.dir.readFileAlloc(t.io, name, a, .limited(65536)));
        held.rewind();
        try expectIds(&held, &old);
        var fresh = try sas.sas7bdat.StreamReader.open(t.allocator, t.io, path, "dest");
        defer fresh.deinit();
        try expectIds(&fresh, &old);
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "fresh.sas7bdat", .{}));
        try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "fresh.labels", .{}));
        try expectFiles(tmp.dir, 6);
    }
    // The same job succeeds without injection, with new labels and no stale CSV.
    try t.expectEqual(0, try run(a, &out, sort, &log, t.io));
    var fresh = try sas.sas7bdat.StreamReader.open(t.allocator, t.io, path, "dest");
    defer fresh.deinit();
    try expectIds(&fresh, &.{ 1, 3 });
    const labels = try tmp.dir.readFileAlloc(t.io, "dest.labels", a, .limited(1024));
    try t.expect(std.mem.indexOf(u8, labels, "Incoming") != null);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "dest.csv", .{}));
    try expectFiles(tmp.dir, 5);
}

test "storage fault: an interrupted native page cannot be published or retried" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "tiny.sas7bdat" });
    var ds = Dataset.init(a, "tiny");
    _ = try ds.addColumn("id", .num);
    var row: [8]u8 = undefined;
    std.mem.writeInt(u64, &row, @bitCast(@as(f64, 77)), .little);
    {
        const io = Fault.arm(.{ .kind = .stream, .skip = 1 });
        var writer = try sas.sas7bdat.StreamWriter.prepare(t.allocator, &ds);
        defer writer.deinit(io);
        try writer.openAtomic(io, path);
        for (1..writer.rows_per_data_page) |_| try writer.writeRawRow(&row);
        try t.expectError(error.NoSpaceLeft, writer.writeRawRow(&row));
        try t.expectError(error.Damaged, writer.writeRawRow(&row));
        try t.expectError(error.Damaged, writer.finish());
        try Fault.check();
    }
    try expectFiles(tmp.dir, 0);
    var writer = try sas.sas7bdat.StreamWriter.prepare(t.allocator, &ds);
    defer writer.deinit(t.io);
    try writer.openAtomic(t.io, path);
    try writer.writeRawRow(&row);
    try writer.finishNew();
    var reader = try sas.sas7bdat.StreamReader.open(t.allocator, t.io, path, "tiny");
    defer reader.deinit();
    // Skip the metadata page, return three bytes of the data page, then EOF.
    reader.io = Fault.arm(.{ .kind = .read, .skip = 1 });
    var values: [1]sas.Value = undefined;
    try t.expectError(error.Damaged, reader.nextRow(&values));
    try Fault.check();
    reader.io = t.io;
    try expectIds(&reader, &.{77});
    try expectFiles(tmp.dir, 1);
}

test "storage fault: a failed WORK flush cannot be retried, read or installed" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var schema = Dataset.init(arena.allocator(), "sample");
    _ = try schema.addColumn("id", .num);
    var counts = resources.Counters{};
    const prev = resources.active;
    resources.active = &counts;
    defer resources.active = prev;
    var budget = sas.engine.Budget{ .parent = t.allocator, .limit = 128 };
    {
        var spool = work.Spool{};
        defer spool.deinit();
        try spool.init(&budget, Fault.arm(.{ .kind = .positional, .skip = 1 }), 8);
        for (1..4) |i| std.mem.writeInt(u64, (try spool.reserve())[0..8], i, .little);
        var rows = work.SpoolRows{ .spool = &spool };
        var raw: [8]u8 = undefined;
        try t.expectError(error.UnfinishedWrite, rows.nextRawInto(&raw));
        try t.expectError(error.SpillIoError, spool.finishWrites());
        try t.expectError(error.SpillIoError, spool.finishWrites());
        try t.expectError(error.SpillIoError, spool.reserve());
        try t.expectError(error.SpillIoError, rows.nextRawInto(&raw));
        try t.expectError(error.SpillIoError, spool.install(&schema));
        try Fault.check();
        try t.expectEqual(0, schema.rowCount());
        try t.expectEqual(19, counts.work_live);
    }
    try t.expectEqual(0, counts.work_live);
    try t.expectEqual(0, budget.used);
    {
        var spool = work.Spool{};
        defer spool.deinit();
        try spool.init(&budget, t.io, 8);
        for (1..4) |i| std.mem.writeInt(u64, (try spool.reserve())[0..8], i, .little);
        try spool.finishWrites();
        var rows = work.SpoolRows{ .spool = &spool };
        var raw: [8]u8 = undefined;
        try t.expect(try rows.nextRawInto(&raw));
        try t.expect(try rows.nextRawInto(&raw));
        spool.io = Fault.arm(.{ .kind = .read });
        try t.expectError(error.IncompleteRead, rows.nextRawInto(&raw));
        try Fault.check();
        try t.expectEqual(2, rows.cursor);
        spool.io = t.io;
        try t.expect(try rows.nextRawInto(&raw));
        try t.expectEqual(3, std.mem.readInt(u64, &raw, .little));
        const ds = try Dataset.cloneOwned(t.allocator, &schema, "sample");
        defer ds.deinit();
        try spool.install(ds);
        try t.expectEqual(3, ds.rowCount());
        ds.work_file.?.io = Fault.arm(.{ .kind = .read });
        try t.expectError(error.Damaged, work.materialize(ds));
        try Fault.check();
        try t.expectEqual(0, ds.rows.items.len);
        ds.work_file.?.io = t.io;
        try ds.work_file.?.read(0, &raw);
        try t.expectEqual(1, std.mem.readInt(u64, &raw, .little));
    }
    try t.expectEqual(0, counts.work_live);
    try t.expectEqual(0, budget.used);
}

pub fn replacements(run: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const prefix = try std.fmt.allocPrint(a, "libname o '{s}'; ", .{dir});
    var out: std.ArrayList(u8) = .empty;
    var log: []const u8 = "";
    const setup = try std.mem.concat(a, u8, &.{
        prefix,
        \\data o.src; length tag $4; label tag='New label'; format id best8.; tag='ab'; id=7; run;
        \\data o.dest; label id='Original'; id=77;output;id=42;output;run;
    });
    try t.expectEqual(0, try run(a, &out, setup, &log, t.io));
    const job = try std.mem.concat(a, u8, &.{ prefix, "options memsize=128k; data o.dest; set o.src; run;" });
    const names = [_][]const u8{ "dest.sas7bdat", "dest.csv", "dest.labels" };
    var saved: [names.len][]const u8 = undefined;
    for (names, &saved) |name, *bytes| bytes.* = try tmp.dir.readFileAlloc(t.io, name, a, .limited(65536));
    const path = try std.fs.path.join(a, &.{ dir, names[0] });
    var first = try sas.sas7bdat.StreamReader.open(t.allocator, t.io, path, "dest");
    defer first.deinit();
    var second = try sas.sas7bdat.StreamReader.open(t.allocator, t.io, path, "dest");
    defer second.deinit();
    var row: [1]sas.Value = undefined;
    try t.expect(try first.nextRow(&row));
    try t.expectEqual(77.0, row[0].num);

    // Force failure after both companions have changed, then try again.
    try t.expectEqual(1, try run(a, &out, job, &log, Fault.arm(.{ .kind = .rename, .suffix = ".sas7bdat" })));
    try Fault.check();
    try t.expectEqual(1, std.mem.count(u8, log, "ERROR"));
    for (names, saved) |name, bytes|
        try t.expectEqualSlices(u8, bytes, try tmp.dir.readFileAlloc(t.io, name, a, .limited(65536)));
    try expectFiles(tmp.dir, 6);
    const old = [_]f64{ 77, 42 };
    {
        var after_failure = try sas.sas7bdat.StreamReader.open(t.allocator, t.io, path, "dest");
        defer after_failure.deinit();
        try expectIds(&after_failure, &old);
    }
    try expectIds(&second, &old);
    second.rewind();
    try t.expectEqual(0, try run(a, &out, job, &log, t.io));
    try expectIds(&first, &.{42});
    try expectIds(&second, &old);
    try t.expectEqualStrings("id", first.dataset().columns.items[0].name);
    try t.expectEqual(2, second.declaredRowCount());
    const ds = try sas.sas7bdat.read(a, try tmp.dir.readFileAlloc(t.io, names[0], a, .limited(65536)), "dest");
    try sas.io.applyLabelSidecar(a, ds, try tmp.dir.readFileAlloc(t.io, names[2], a, .limited(1024)));
    try t.expectEqual(1, ds.rowCount());
    const cols = ds.columns.items;
    try t.expectEqual(2, cols.len);
    try t.expectEqualStrings("tag", cols[0].name);
    try t.expectEqual(4, cols[0].len.?);
    try t.expectEqualStrings("New label", cols[0].label.?);
    try t.expectEqualStrings("id", cols[1].name);
    try t.expect(cols[1].label == null);
    try t.expect(std.ascii.eqlIgnoreCase("best8.", cols[1].format.?));
    try t.expectEqualStrings("ab", std.mem.trimEnd(u8, ds.rows.items[0][0].str, " "));
    try t.expectEqual(7.0, ds.rows.items[0][1].num);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, names[1], .{}));
    try expectFiles(tmp.dir, 5);
}

/// Trigger the real unwind paths with a tiny budget, without timing a signal.
pub fn cancellations(run: anytype) !void {
    const cancel = sas.engine.cancel;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const prefix = try std.fmt.allocPrint(a, "libname o '{s}'; ", .{dir});
    var out: std.ArrayList(u8) = .empty;
    var log: []const u8 = "";
    const setup = try std.mem.concat(a, u8, &.{
        prefix,
        \\data o.src(index=(id)); length tag $48; label id='Incoming'; tag='x'; do id=2048 to 1 by -1;output;end;run;
        \\data o.dest; label id='Original'; id=77;output;id=42;output;run;
    });
    try t.expectEqual(0, try run(a, &out, setup, &log, t.io));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "other", .data = "untouched" });
    const names = [_][]const u8{ "dest.sas7bdat", "dest.csv", "dest.labels", "other" };
    var saved: [names.len][]const u8 = undefined;
    for (names, &saved) |name, *bytes| bytes.* = try tmp.dir.readFileAlloc(t.io, name, a, .limited(65536));
    const path = try std.fs.path.join(a, &.{ dir, names[0] });
    var held = try sas.sas7bdat.StreamReader.open(t.allocator, t.io, path, "dest");
    defer held.deinit();
    sas.engine.spill.setWorkDir(dir);
    defer sas.engine.spill.setWorkDir(null);

    const sort = "proc sort data=o.src out=o.dest; by id; run;";
    const copy = "data o.dest; set o.src; run;";
    const join = "proc sql; create table o.dest as select a.id,b.tag from o.src a inner join o.src b on a.id=b.id; quit;";
    const options = "options memsize=128k nosyntaxcheck; ";
    const Case = struct { at: cancel.Point, job: []const u8, skip: usize = 0, spilled: bool = false };
    for ([_]Case{
        .{ .at = .scan, .job = copy },
        // All tags match. Cancel inside a transaction group, after explicit
        // OUTPUT has already staged several batches in the replacement.
        .{ .at = .data, .job = "data o.dest; update o.src(obs=1) o.src; by tag; output; run;", .skip = 1100 },
        .{ .at = .sort_run, .job = sort },
        .{ .at = .sort_worker, .job = "options memsize=1m; proc sort data=o.src out=o.dest threads equals; by id; run;" },
        .{ .at = .merge, .job = sort, .skip = 1, .spilled = true },
        .{ .at = .work_flush, .job = "data w; set o.src; run;", .spilled = true },
        .{ .at = .publish, .job = "data w; set o.src; run;", .spilled = true },
        .{ .at = .index_probe, .job = "data o.dest; do j=1 to 2048; set o.src point=j; output; end; stop; run;", .skip = 1000 },
        .{ .at = .index_probe, .job = "data o.dest; do id=1 to 2048; set o.src key=id; output; end; stop; run;", .skip = 40, .spilled = true },
        .{ .at = .index_build, .job = join, .spilled = true },
        .{ .at = .index_probe, .job = join, .skip = 3, .spilled = true },
        .{
            .at = .index_probe,
            .job = "proc sql; create table o.dest as select a.id,b.tag,c.tag as tag2 from o.src a inner join o.src b on a.id=b.id inner join o.src c on a.id=c.id; quit;",
            .skip = 6,
            .spilled = true,
        },
        .{ .at = .publish, .job = "proc sql; select id from o.src; quit;" },
        .{ .at = .data, .job = "%macro loop; %do i=1 %to 3; data o.dest; set o.src; run; %put SHOULD_NOT_RUN; %end; %mend; %loop;", .skip = 20 },
        .{ .at = .data, .job = "data o.dest; array a[2] _temporary_ (1 2); do id=1 to 2048; a[1]+id; output; end; run;", .skip = 75 },
        .{ .at = .output, .job = copy },
        .{ .at = .publish, .job = copy },
        .{ .at = .publish, .job = "data o.dest w o.second; set o.src; run;", .skip = 1, .spilled = true },
        .{ .at = .output, .job = "data o.dest w o.second; set o.src; run;", .skip = 1, .spilled = true },
    }) |case| {
        if (@import("builtin").single_threaded and case.at == .sort_worker) continue;
        var counts = resources.Counters{};
        const previous = resources.active;
        resources.active = &counts;
        defer resources.active = previous;
        const job = try std.mem.concat(a, u8, &.{ prefix, options, case.job, " %put SHOULD_NOT_RUN; data o.unexpected; set o.src; run;" });
        var token = cancel.Token{ .at = case.at, .skip = case.skip };
        {
            const saved_token = cancel.bind(&token);
            defer _ = cancel.bind(saved_token);
            const rc = try run(a, &out, job, &log, t.io);
            errdefer std.debug.print("cancellation at {t}: {s}\n", .{ case.at, log });
            try t.expect(token.requested());
            try t.expectEqual(1, rc);
            try t.expectEqual(1, std.mem.count(u8, log, "ERROR"));
            try t.expectEqual(1, std.mem.count(u8, log, "Execution cancelled by user."));
            try t.expect(std.mem.indexOf(u8, log, "SHOULD_NOT_RUN") == null);
            try t.expectEqual(0, out.items.len);
            if (case.spilled) try t.expect(counts.temp_written > 0);
        }
        try t.expectEqual(0, counts.work_live);
        for (names, saved) |name, bytes|
            try t.expectEqualSlices(u8, bytes, try tmp.dir.readFileAlloc(t.io, name, a, .limited(65536)));
        try expectFiles(tmp.dir, 7);
        held.rewind();
        try expectIds(&held, &.{ 77, 42 });
    }
    try t.expectEqual(0, try run(a, &out, try std.mem.concat(a, u8, &.{ prefix, options, sort }), &log, t.io));
    var fresh = try sas.sas7bdat.StreamReader.open(t.allocator, t.io, path, "dest");
    defer fresh.deinit();
    try t.expectEqual(2048, fresh.declaredRowCount());
    held.rewind();
    try expectIds(&held, &.{ 77, 42 });
}
