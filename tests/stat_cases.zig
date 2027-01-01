//! Test-only adapter for scripts/test_stat_cases.py. Keep the reference
//! calculations in Python and read the generated input via real WORK storage.
const std = @import("std");
const sas = @import("sas");
const stats = sas.stat_stream;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3 or args.len > 5) return error.BadArguments;
    const kib = try std.fmt.parseInt(usize, args[1], 10);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], init.arena.allocator(), .limited(1024 * 1024));
    var budget = sas.engine.Budget{ .parent = init.gpa, .limit = kib * 1024 };
    defer std.debug.assert(budget.used == 0);
    const ds = try sas.dataset.Dataset.createOwned(init.gpa, "work.cases");
    defer ds.deinit();
    for ([_][]const u8{ "g", "class", "x", "y", "f", "w" }) |col| _ = try ds.addColumn(col, .num);
    {
        var spool = sas.engine.work.Spool{};
        try spool.init(&budget, init.io, 48);
        defer spool.deinit();
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            const raw = try spool.reserve();
            for (0..6) |i| {
                const field = fields.next() orelse return error.MissingField;
                const value = if (std.mem.eql(u8, field, ".")) sas.Value.missing.num else try std.fmt.parseFloat(f64, field);
                sas.engine.column_table.writeF64(raw[8 * i ..], value);
            }
            if (fields.next() != null) return error.ExtraField;
        }
        try spool.install(ds);
        if (ds.rowCount() * 48 > budget.limit / 8 and ds.work_file == null) return error.ExpectedDisk;
    }

    // An extra test pass reads a small generated fixture from a native
    // file. Only the test producer needs the resident copy.
    var native: ?sas.sas7bdat.StreamReader = null;
    defer if (native) |*input| input.deinit();
    if (args.len == 4) {
        if (ds.work_file != null) return error.ExpectedResidentFixture;
        const bytes_out = try sas.sas7bdat.write(init.arena.allocator(), ds);
        {
            const file = try std.Io.Dir.cwd().createFile(init.io, args[3], .{ .exclusive = true });
            defer file.close(init.io);
            try file.writeStreamingAll(init.io, bytes_out);
        }
        native = try sas.sas7bdat.StreamReader.open(budget.allocator(), init.io, args[3], ds.name);
    }
    const source: sas.engine.batch.Source = if (native) |*input| .{ .native = input } else if (ds.work_file != null) .{ .work = ds } else .{ .memory = ds };
    var reader = try stats.Reader.open(&budget, source, .{
        .columns = &.{ 0, 1, 2, 3, 4, 5 },
        .roles = .{ .by = &.{0}, .analysis = &.{ 2, 3 }, .frequency = 4, .weight = 5 },
    });
    defer reader.deinit();
    if (args.len == 5) return extended(init.io, &budget, &reader, args[3], args[4]);
    const policy = stats.selection.Policy{ .missing_columns = &.{ 2, 3 }, .frequency = .truncate_positive, .weight = .positive_only };
    var dict = try stats.ClassStore.build(&budget, init.io, &reader, .{
        .column = 1,
        .policy = policy,
        .membership = .{ .missing = .include },
        .ordering = .data,
    });
    defer dict.deinit();
    var by = try stats.groups.Cursor.init(budget.allocator(), &reader.descriptor, reader.roles.by, &.{}, true);
    defer by.deinit();
    var d = sas.diag.Diagnostics.init(init.arena.allocator());
    var buf: [4096]u8 = undefined;
    var writer = std.Io.File.Writer.initStreaming(.stdout(), init.io, &buf);
    const out = &writer.interface;
    while (try reader.nextSelected(policy)) |obs| {
        _ = try by.push(obs.cells, &d);
        const level = try dict.lookup(obs.cells[1]) orelse return error.MissingLevel;
        try out.print("{d} {d} {d} {d:.0} {d:.0} {d:.0}\n", .{
            obs.source_number, by.number, level, obs.frequency.num, obs.weight.num, (try dict.level(level)).frequency,
        });
    }
    try out.flush();
}

const Summary = struct {
    out: *std.Io.Writer,
    pub fn emit(self: *Summary, rank: usize, m: stats.aggregate.Moments) !void {
        try self.out.print("M {d} {d} {d} {d} {d} {d}\n", .{ rank, m.valid.n, m.nmiss, m.valid.sumw, m.mean, m.css });
    }
};

const Distribution = struct {
    out: *std.Io.Writer,
    pub fn emit(self: *Distribution, rank: usize, x: f64, c: stats.aggregate.Counts) !void {
        try self.out.print("D {d} {d} {d} {d}\n", .{ rank, x, c.n, c.sumw });
    }
};

fn extended(io: std.Io, budget: *sas.engine.Budget, reader: *stats.Reader, mode: []const u8, name: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var writer = std.Io.File.Writer.initStreaming(.stdout(), io, &buf);
    const out = &writer.interface;
    if (std.mem.eql(u8, mode, "glm")) {
        try glmCases(io, budget, reader, out, name);
        return out.flush();
    }
    if (std.mem.eql(u8, mode, "fit")) {
        const full = std.mem.eql(u8, name, "aliases");
        const with_class = full or std.mem.eql(u8, name, "class");
        const levels = if (with_class) try stats.ClassStore.build(budget, io, reader, .{
            .column = 1,
            .ordering = .internal,
            .policy = .{ .missing_columns = &.{ 2, 3 }, .frequency = .truncate_positive, .weight = .positive_only },
        }) else null;
        defer if (levels) |store| store.deinit();
        const effect = if (levels) |store| [_]stats.design.Effect{.{ .store = store, .reference = if (full) null else 0 }} else undefined;
        var rows = try stats.design.Reader.open(budget, reader, .{
            .response = 3,
            .numeric = if (full) &.{ 2, 2 } else &.{2},
            .classes = if (with_class) &effect else &.{},
        });
        defer rows.deinit();
        for ([_]bool{ false, true }) |log_link| {
            var fit = if (log_link) try stats.design.poissonLog(&rows, 100) else try stats.design.leastSquares(&rows);
            defer fit.deinit();
            if (full) {
                try out.print("X {d}", .{fit.rank});
                for (fit.aliased) |alias| try out.print(" {d}", .{@intFromBool(alias)});
                try out.writeByte('\n');
                continue;
            }
            const loss = switch (fit.criterion) {
                inline else => |x| x,
            };
            try out.print("{s} {d} {d} {d} {d}", .{ if (log_link) "P" else "R", fit.rows, fit.n, fit.rank, loss });
            for (fit.beta) |b| try out.print(" {d}", .{b});
            for (fit.se) |se| try out.print(" {d}", .{se});
            try out.writeByte('\n');
        }
        try out.print("B {d}\n", .{budget.peak});
        return out.flush();
    }
    const shell = std.mem.eql(u8, name, "shell");
    const ordering = if (shell) stats.classes.Order.freq else std.meta.stringToEnum(stats.classes.Order, name) orelse return error.BadArguments;
    var store = try stats.ClassStore.build(budget, io, reader, .{
        .column = 1,
        .ordering = ordering,
        .ties = if (shell) .shell_formatted else .internal,
        .policy = .{ .frequency = .truncate_positive, .weight = .positive_only },
    });
    defer store.deinit();
    try out.print("C {d} {d}\n", .{ store.count, store.diskBytes() });
    for (0..store.count) |rank| {
        const item = try store.level(rank);
        try out.print("L {d} {d} {d}\n", .{ item.value.num, item.first_row, item.frequency });
        if ((try store.lookup(item.value)) != rank) return error.BadRank;
    }
    if ((try store.lookup(.{ .num = 1e20 })) != null) return error.BadRank;
    if (std.mem.eql(u8, mode, "summaries")) {
        var m = Summary{ .out = out };
        var d = Distribution{ .out = out };
        const a = try stats.aggregate.summarize(reader, store, 2, &m);
        const b = try stats.aggregate.distribution(reader, store, 2, &d);
        try out.print("A {d} {d} {d}\n", .{ a.spill_write, b.spill_write, budget.peak });
    }
    try out.flush();
}

/// The first field holds trials in grouped logistic tests. Other fixtures
/// use binary outcomes or a positive continuous response.
fn glmCases(io: std.Io, budget: *sas.engine.Budget, input: *stats.Reader, out: *std.Io.Writer, name: []const u8) !void {
    const wide = std.mem.eql(u8, name, "wide");
    const cross = std.mem.eql(u8, name, "cross");
    const binary = std.mem.eql(u8, name, "binary");
    const family: stats.glm.Family = if (wide or cross or binary) .binomial_logit else if (std.mem.eql(u8, name, "gamma")) .gamma_log else if (std.mem.eql(u8, name, "inverse")) .inverse_gaussian_log else if (std.mem.eql(u8, name, "nb")) .{ .negative_binomial_log = 0.5 } else return error.BadArguments;
    const levels = if (wide or cross) try stats.ClassStore.build(budget, io, input, .{
        .column = 1,
        .ordering = .internal,
        .policy = .{ .frequency = .truncate_positive, .weight = .positive_only, .missing_columns = &.{ 0, 2, 3 } },
    }) else null;
    defer if (levels) |s| s.deinit();
    const effects = if (levels) |s| [_]stats.design.Effect{.{ .store = s, .reference = 0 }} else undefined;
    const interaction = [_]stats.design.Interaction{.{ .numeric = &.{2}, .classes = &effects }};
    var reader = try stats.design.Reader.open(budget, input, .{
        .response = 3,
        .trials = if (cross or wide) 0 else null,
        .numeric = if (wide) &.{} else &.{2},
        .classes = if (levels != null) &effects else &.{},
        .interactions = if (cross) &interaction else &.{},
    });
    defer reader.deinit();
    // Measure live fit allocations independently of the initial sort.
    const discovery_peak = budget.peak;
    budget.peak = budget.used;
    var fit = try stats.glm.fit(&reader, .{ .family = family });
    defer fit.deinit();
    if (reader.x.len != 0) return error.UnexpectedDenseRow;
    try out.print("G {d} {d} {d} {d} {d} {d}\n", .{ fit.rows, fit.n, fit.rank, fit.trials orelse 0, fit.deviance.?, fit.criterion.pearson });
    for (fit.beta, fit.se, 0..) |b, se, i| try out.print("V {d} {d} {d}\n", .{ i, b, se });
    try out.print("B {d} {d} {d} {d}\n", .{ budget.peak, discovery_peak, fit.information_entries, if (levels) |s| s.diskBytes() else 0 });
}
