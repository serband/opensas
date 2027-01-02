//! Bounded MEANS/SUMMARY ODS OUTPUT. Admit a complete procedure before
//! reading any records. Unsupported combinations stay with runMeans.
const std = @import("std");
const sas = @import("sas");
const batch = sas.engine.batch;
const agg = sas.engine.aggregate;
const ct = sas.engine.column_table;
const output = sas.engine.output;
const summary = sas.proc.ods_summary;
const Token = sas.lexer.Token;
const Kind = sas.proc.StatKind;
const Dataset = sas.dataset.Dataset;
const eq = std.ascii.eqlIgnoreCase;
const Allocator = std.mem.Allocator;

fn column(t: Token) bool {
    return t.tag == .name and !eq(t.text, "_all_") and !eq(t.text, "_numeric_") and !eq(t.text, "_character_");
}

pub const Request = struct {
    input: []const u8 = "",
    class: []const Token = &.{},
    by: sas.proc.ProcBy = .{ .names = &.{}, .desc = &.{}, .notsorted = false },
    weight: ?[]const u8 = null,
    freq: ?[]const u8 = null,
    exclude: bool = false,
    vardef: sas.proc.VarDef = .df,
    heads: []const []const u8 = &.{},
    vars: []const Token = &.{},
    stats: []const Kind = &.{},
    maxdec: ?u8 = null,
    missing: bool = false,
    nonobs: bool = false,

    pub fn parse(a: Allocator, d: *sas.diag.Diagnostics, toks: []const Token) !?Request {
        var q = Request{};
        var silent = eq(toks[1].text, "summary");
        var stats: std.ArrayList(Kind) = .empty;
        var heads: std.ArrayList([]const u8) = .empty;
        var i: usize = 2;
        while (i < toks.len and toks[i].tag != .semicolon) : (i += 1) {
            if (toks[i].tag != .name) return null;
            const kw = toks[i].text;
            if (eq(kw, "data") and i + 2 < toks.len and toks[i + 1].tag == .eq and toks[i + 2].tag == .name and q.input.len == 0) {
                q.input = toks[i + 2].text;
                i += 2;
            } else if (eq(kw, "maxdec") and i + 2 < toks.len and toks[i + 1].tag == .eq and toks[i + 2].tag == .number) {
                q.maxdec = std.fmt.parseInt(u8, toks[i + 2].text, 10) catch return null;
                if (q.maxdec.? > 8) return null;
                i += 2;
            } else if (eq(kw, "vardef") and i + 2 < toks.len and toks[i + 1].tag == .eq and toks[i + 2].tag == .name) {
                q.vardef = sas.proc.varDefFromName(toks[i + 2].text) orelse return null;
                i += 2;
            } else if (eq(kw, "exclnpwgt")) {
                q.exclude = true;
            } else if (eq(kw, "print")) {
                silent = false;
            } else if (eq(kw, "noprint")) {
                silent = true;
            } else if (eq(kw, "nonobs")) {
                q.nonobs = true;
            } else if (eq(kw, "missing")) {
                q.missing = true;
            } else if (!eq(kw, "nway")) {
                const k = sas.proc.statFromKw(kw) orelse return null;
                if (k == .mode or k == .skewness or k == .kurtosis) return null;
                const head = sas.proc.statHeadOverride(kw);
                for (stats.items, heads.items) |prior, h| {
                    if (k == prior and eq(head, h)) break;
                } else {
                    try stats.append(a, k);
                    try heads.append(a, head);
                }
            }
        }
        if (silent or q.input.len == 0 or i == toks.len) return null;
        q.heads = heads.items;
        q.stats = if (stats.items.len == 0) &sas.proc.default_stats else stats.items;
        i += 1;
        while (i < toks.len and toks[i].tag != .eof) {
            if (toks[i].tag == .semicolon) {
                i += 1;
                continue;
            }
            if (toks[i].tag != .name) return null;
            if (eq(toks[i].text, "run")) {
                i += 1;
                break;
            }
            if (eq(toks[i].text, "by") and q.by.names.len == 0) {
                var names: std.ArrayList([]const u8) = .empty;
                try sas.proc.parseProcBy(a, d, toks, &i, &names);
                q.by = try sas.proc.decodeProcBy(a, names.items);
            } else if (eq(toks[i].text, "weight") or eq(toks[i].text, "freq")) {
                const field = if (eq(toks[i].text, "weight")) &q.weight else &q.freq;
                if (field.* != null or i + 1 >= toks.len or !column(toks[i + 1])) return null;
                field.* = toks[i + 1].text;
                i += 2;
            } else {
                const list = if (eq(toks[i].text, "class")) &q.class else if (eq(toks[i].text, "var")) &q.vars else return null;
                if (list.len != 0) return null;
                i += 1;
                const start = i;
                while (i < toks.len and column(toks[i])) i += 1;
                if (i == start) return null;
                list.* = toks[start..i];
            }
            if (i == toks.len or toks[i].tag != .semicolon) return null;
            i += 1;
        }
        for (toks[i..]) |tok| if (tok.tag != .eof and tok.tag != .semicolon) return null;
        return q;
    }

    pub fn bind(q: Request, a: Allocator, ds: *const Dataset, count: usize) !?Bound {
        var columns: std.ArrayList(usize) = .empty;
        for (q.by.names) |key| {
            const ci = ds.indexOf(key) orelse return null;
            if (std.mem.indexOfScalar(usize, columns.items, ci) != null) return null;
            try columns.append(a, ci);
        }
        for (q.class) |key| {
            const ci = ds.indexOf(key.text) orelse return null;
            if (ds.columns.items[ci].format != null or std.mem.indexOfScalar(usize, columns.items, ci) != null) return null;
            try columns.append(a, ci);
        }
        const keys = columns.items.len;
        for ([_]?[]const u8{ q.weight, q.freq }) |name| if (name) |nm| {
            const ci = ds.indexOf(nm) orelse return null;
            if (ds.columns.items[ci].type != .num) return null;
            try columns.append(a, ci);
        };
        const roles = columns.items.len;
        if (q.vars.len == 0) {
            for (ds.columns.items, 0..) |c, ci| {
                if (c.type == .num and std.mem.indexOfScalar(usize, columns.items[0..roles], ci) == null) try columns.append(a, ci);
            }
        } else for (q.vars) |v| {
            const ci = ds.indexOf(v.text) orelse return null;
            if (ds.columns.items[ci].type != .num or std.mem.indexOfScalar(usize, columns.items, ci) != null) return null;
            try columns.append(a, ci);
        }
        if (columns.items.len == roles) return null;
        return .{
            .request = q,
            .columns = columns.items,
            .linguistic = ds.sortseq_linguistic orelse sas.io.global_sortseq_linguistic,
            .opts = .{
                .by = columns.items[0..q.by.names.len],
                .class = columns.items[q.by.names.len..keys],
                .variables = columns.items[roles..],
                .stats = q.stats,
                .heads = q.heads,
                .nobs = !q.nonobs,
                .maxdec = q.maxdec,
                .count_width = if (q.freq != null) 12 else std.fmt.count("{d}", .{count}),
            },
        };
    }
};

pub const Bound = struct {
    request: Request,
    columns: []const usize,
    linguistic: bool,
    opts: summary.Options,

    fn keyCount(b: Bound) usize {
        return b.opts.by.len + b.opts.class.len;
    }

    fn roles(b: Bound) usize {
        return b.columns.len - b.opts.variables.len;
    }

    fn fields(b: Bound) usize {
        return if (b.roles() == b.keyCount()) 1 else 3;
    }
};

/// Add a run number before the BY columns. Repeated NOTSORTED keys must
/// stay separate, and DESCENDING keys retain their original encounter order.
/// Validation precedes the CLASS missing filter on every pass.
const Input = struct {
    bound: Bound,
    rows: batch.Rows,
    cells: []sas.Value,
    prev: []sas.Value,
    positions: []usize,
    key: []u8,
    by_width: usize,
    descriptor: *const Dataset,
    diags: *sas.diag.Diagnostics,
    ordinal: usize = 0,
    selected: usize = 0,
    pending: bool = false,
    series: usize = 0,
    distribution: bool,
    f: f64 = 1,
    w: f64 = 1,

    pub fn rewind(self: *Input) void {
        self.rows.rewind();
        self.ordinal = 0;
        self.selected = 0;
        self.pending = false;
        self.series = 0;
    }

    fn load(self: *Input) !bool {
        const b = self.bound;
        const q = b.request;
        const nby = b.opts.by.len;
        while (try self.rows.nextValues(self.cells)) {
            self.f = if (q.freq != null) @trunc(self.cells[b.roles() - 1].num) else 1;
            if (!(self.f >= 1)) continue;
            self.w = if (q.weight != null) self.cells[b.keyCount()].num else 1;
            if (self.w <= 0) self.w = if (q.exclude) sas.Value.missing.num else 0;

            // The ordinary procedure validates sorted keys before filtering,
            // then makes NOTSORTED runs from the remaining observations.
            const skip = if (q.missing) false else for (self.cells[nby..b.keyCount()]) |cell| {
                if (cell.isMissing() or (cell == .str and cell.str.len == 0)) break true;
            } else false;
            if (skip and q.by.notsorted) continue;
            const changed = nby > 0 and (self.ordinal == 0 or !sas.proc.byEqual(self.cells, self.prev, self.positions));
            if (changed and self.ordinal != 0 and !q.by.notsorted) {
                if (sas.proc.byOrderViolation(self.cells, self.prev, self.positions, q.by.desc, b.linguistic)) |k|
                    return self.diags.fail(error.ParseError, 0, "Data set {s} is not sorted in {s} sequence.", .{ q.input, if (q.by.desc[k]) "descending" else "ascending" });
            }
            if (changed) {
                self.ordinal += 1;
                ct.writeF64(self.key, @floatFromInt(self.ordinal));
            }
            const prefix: usize = if (nby > 0) 8 else 0;
            var off = prefix;
            for (self.cells[0..b.keyCount()], self.rows.scan.batch.projection.schema[0..b.keyCount()]) |cell, spec| {
                const dst = self.key[off..][0..spec.width];
                switch (cell) {
                    .num => |x| ct.writeF64(dst, if (x == 0) 0 else x),
                    .str => |s| ct.writeCharPadded(dst, s),
                }
                off += spec.width;
            }
            if (changed) sas.engine.work.unpackPrefix(self.descriptor, self.key[prefix..][0..self.by_width], self.prev);
            if (skip) continue;
            self.selected += 1;
            return true;
        }
        return false;
    }

    pub fn finishIfExhausted(self: *Input) !bool {
        if (!self.pending) self.pending = try self.load();
        return !self.pending;
    }

    pub fn nextRawInto(self: *Input, dst: []u8) !bool {
        if (try self.finishIfExhausted()) return false;
        @memcpy(dst[0..self.key.len], self.key);
        const values = self.cells[self.bound.roles()..];
        var raw = dst[self.key.len..];
        if (self.distribution) {
            // Unpivot the projection for one external ordering of all variables.
            ct.writeF64(raw, @floatFromInt(self.series));
            ct.writeF64(raw[8..], values[self.series].num);
            ct.writeF64(raw[16..], self.f);
            ct.writeF64(raw[24..], self.w);
            self.series += 1;
            if (self.series < values.len) return true;
            self.series = 0;
        } else for (values) |x| {
            ct.writeF64(raw, x.num);
            if (self.bound.fields() == 3) {
                ct.writeF64(raw[8..], self.f);
                ct.writeF64(raw[16..], self.w);
            }
            raw = raw[self.bound.fields() * 8 ..];
        }
        self.pending = false;
        return true;
    }
};

const State = struct {
    moments: sas.stat_stream.aggregate.Moments = .{},
    observations: f64 = 0,
    sum: f64 = 0,
    uss: f64 = 0,

    fn update(self: *State, x: f64, f: f64, w: f64) !void {
        self.observations += f;
        if (!(self.observations <= 0x1p53)) return error.Overflow;
        if (std.math.isNan(w)) return;
        try self.moments.update(x, f, w);
        if (!std.math.isNan(x)) {
            self.sum += f * w * x;
            self.uss += f * w * x * x;
        }
    }

    fn statistics(self: State, vd: sas.proc.VarDef) sas.proc.Stats {
        const m = self.moments;
        const n = m.valid.n;
        const sw = m.valid.sumw;
        const divisor = switch (vd) {
            .df => n - 1,
            .n => n,
            .wgt => sw,
            .wdf => sw - 1,
        };
        const miss = sas.Value.missing.num;
        return .{
            .n = @intFromFloat(n),
            .sumw = sw,
            .mean = m.mean,
            .min = m.min,
            .max = m.max,
            .sum = if (n == 0) miss else self.sum,
            .css = m.css,
            .uss = if (sw == 0) miss else self.uss,
            .std = if (divisor <= 0 or sw == 0) miss else @sqrt(m.css / divisor),
            .se_ok = vd == .df,
            .median = miss,
            .q1 = miss,
            .q3 = miss,
        };
    }
};

fn Packed(comptime width: usize) type {
    return struct {
        pub const fields = width;
        state: State = .{},
        pub fn updatePacked(self: *@This(), bytes: []const u8) !void {
            try self.state.update(ct.readF64(bytes), if (width == 1) 1 else ct.readF64(bytes[8..]), if (width == 1) 1 else ct.readF64(bytes[16..]));
        }
    };
}

const Sink = struct {
    result: *summary.Table,
    bound: Bound,
    writer: *output.Writer,
    scratch: []u8,

    fn start(self: *Sink, key: []const u8, observations: f64) void {
        const t = self.result;
        const prefix: usize = if (self.bound.opts.by.len != 0) 8 else 0;
        sas.engine.work.unpackPrefix(&t.ds, key[prefix..], t.cells[0..self.bound.keyCount()]);
        t.frequency(@intFromFloat(observations));
    }

    fn measure(self: *Sink, v: usize, s: sas.proc.Stats, nmiss: f64) void {
        const o = self.bound.opts;
        const alpha = sas.proc.clmAlphaKinds(o.stats, o.alpha);
        for (o.stats, 0..) |k, j| self.result.set(v, j, if (k == .nmiss) nmiss else sas.proc.statValueA(k, s, alpha));
    }

    fn write(self: *Sink) !void {
        try self.writer.writeValues(&self.result.ds, self.result.cells, self.scratch);
    }

    pub fn emit(self: *Sink, key: []const u8, states: anytype) !void {
        self.start(key, states[0].state.observations);
        for (states, 0..) |st, v| self.measure(v, st.state.statistics(self.bound.request.vardef), st.state.moments.nmiss);
        try self.write();
    }
};

/// Only the current variable's distinct positive masses need replay. The
/// tail stays in RAM, and large groups reuse one anonymous scratch file.
const Distribution = struct {
    sink: *Sink,
    key: []u8,
    pairs: sas.engine.work.Spool = .{},
    v: ?usize = null,
    state: State = .{},
    last: f64 = 0,
    mass: f64 = 0,

    fn save(self: *Distribution) !void {
        if (self.mass == 0) return;
        const pair = try self.pairs.reserve();
        ct.writeF64(pair, self.last);
        ct.writeF64(pair[8..], self.mass);
        self.mass = 0;
    }

    fn finishMeasure(self: *Distribution) !void {
        const v = self.v orelse return;
        try self.save();
        var stats = self.state.statistics(self.sink.bound.request.vardef);
        var ranks = summary.quantiles.Ranks{ .total = stats.sumw };
        const p = &self.pairs;
        // Reuse the existing buffer both for a small distribution and
        // for sequential reads after a large one has been sealed.
        if (p.written == 0) {
            for (0..p.rows) |i| ranks.accept(ct.readF64(p.buf[i * 16 ..]), ct.readF64(p.buf[i * 16 + 8 ..]));
        } else {
            try p.finishWrites();
            var reader = sas.engine.work.SpoolRows{ .spool = p };
            var pair: [16]u8 = undefined;
            while (try reader.nextRawInto(&pair)) ranks.accept(ct.readF64(&pair), ct.readF64(pair[8..]));
        }
        ranks.finish(&stats);
        if (v == 0) self.sink.start(self.key, self.state.observations);
        self.sink.measure(v, stats, self.state.moments.nmiss);
        if (v + 1 == self.sink.bound.opts.variables.len) try self.sink.write();
        p.resetRows();
        self.state = .{};
    }

    pub fn appendRawRow(self: *Distribution, row: []const u8) !void {
        const key = row[0..self.key.len];
        const data = row[self.key.len..];
        const v: usize = @intFromFloat(ct.readF64(data));
        if (self.v != v or !std.mem.eql(u8, self.key, key)) {
            try self.finishMeasure();
            @memcpy(self.key, key);
            self.v = v;
        }
        const x = ct.readF64(data[8..]);
        const f = ct.readF64(data[16..]);
        const w = ct.readF64(data[24..]);
        try self.state.update(x, f, w);
        if (!std.math.isNan(x) and w > 0) {
            if (x != self.last) try self.save();
            self.last = x;
            self.mass += f * w;
        }
    }
};

fn aggregate(budget: *sas.engine.Budget, io: std.Io, input: *Input, sink: *Sink, count: ?usize) !agg.Metrics {
    const b = input.bound;
    const a = budget.allocator();
    const measures = b.opts.variables.len;
    const prefix: usize = if (b.opts.by.len > 0) 1 else 0;
    const keys_len = prefix + b.keyCount();
    const dist = input.distribution;
    const schema = try a.alloc(ct.ColSpec, keys_len + if (dist) @as(usize, 4) else measures * b.fields());
    defer a.free(schema);
    @memset(schema, ct.ColSpec.num("value"));
    @memcpy(schema[prefix..keys_len], input.rows.scan.batch.projection.schema[0..b.keyCount()]);
    const keys = try a.alloc(sas.engine.external_sort.SortKey, keys_len + if (dist) @as(usize, 2) else 0);
    defer a.free(keys);
    for (keys, 0..) |*k, i| k.* = .{ .col = i };
    if (dist) {
        const key = try a.alloc(u8, input.key.len);
        defer a.free(key);
        var reducer = Distribution{ .sink = sink, .key = key };
        try reducer.pairs.init(budget, io, 16);
        defer reducer.pairs.deinit();
        const n = if (count) |rows| rows *| measures else null;
        const ordered = try sas.engine.order.executeRows(budget, io, schema, n, input, &reducer, .{ .keys = keys });
        try reducer.finishMeasure();
        if (ordered.stats.rows_in != input.selected *| measures or ordered.stats.rows_out != ordered.stats.rows_in) return error.IncompleteRead;
        return .{ .strategy = .sorted, .groups = sink.writer.rows_written, .selected = input.selected, .runs = ordered.stats.runs_created, .passes = ordered.stats.merge_passes, .spill_write = ordered.pool.bytes_written_disk, .spill_read = ordered.pool.bytes_read_disk };
    }
    if (keys_len > 0) {
        if (b.fields() == 1) return agg.reduceWith(Packed(1), budget, io, schema, keys, count, input, sink);
        return agg.reduceWith(Packed(3), budget, io, schema, keys, count, input, sink);
    }
    const states = try a.alloc(Packed(1), measures);
    defer a.free(states);
    @memset(states, .{});
    while (try input.load()) {
        for (states, input.cells[b.roles()..]) |*s, x| try s.state.update(x.num, input.f, input.w);
    }
    if (input.selected > 0) try sink.emit(&.{}, states);
    return .{ .selected = input.selected, .groups = sink.writer.rows_written };
}

pub fn execute(budget: *sas.engine.Budget, io: std.Io, source: batch.Source, range: sas.io.ObservationRange, b: Bound, target: output.Target, result: *summary.Table, diags: *sas.diag.Diagnostics) !agg.Metrics {
    const a = budget.allocator();
    const schema = try batch.fileSchema(a, source, b.columns);
    defer a.free(schema);
    var writer = try output.Writer.open(budget, io, target, &result.ds);
    defer writer.deinit(io);
    const scratch = try a.alloc(u8, writer.width);
    defer a.free(scratch);
    var sink = Sink{ .result = result, .bound = b, .writer = &writer, .scratch = scratch };
    const nby = b.opts.by.len;
    const key = try a.alloc(u8, (try ct.rowByteWidth(schema[0..b.keyCount()])) + if (nby > 0) @as(usize, 8) else 0);
    defer a.free(key);
    const cells = try a.alloc(sas.Value, b.columns.len);
    defer a.free(cells);
    const previous = try a.alloc(sas.Value, nby);
    defer a.free(previous);
    const positions = try a.alloc(usize, nby);
    defer a.free(positions);
    for (positions, 0..) |*p, i| p.* = i;
    var scan = try batch.Scan.open(budget, source, .{ .columns = b.columns, .schema = schema }, .all, 1024);
    defer scan.batch.deinit();
    scan.range = range;
    var input = Input{ .bound = b, .rows = .{ .scan = &scan }, .cells = cells, .prev = previous, .positions = positions, .key = key, .by_width = try ct.rowByteWidth(schema[0..nby]), .descriptor = &result.ds, .diags = diags, .distribution = summary.quantiles.needed(b.opts.stats) };
    var stats = try aggregate(budget, io, &input, &sink, source.count());
    stats.rows = scan.rows;
    stats.batches = scan.batches;
    if (stats.selected != input.selected or stats.groups != writer.rows_written) return error.IncompleteRead;
    if (source.count()) |n| if (stats.rows != @min(n, range.last)) return error.IncompleteRead;
    if (stats.groups != 0) try writer.finish(true);
    return stats;
}

pub fn copyToNative(budget: *sas.engine.Budget, io: std.Io, target: output.Target, ds: *const Dataset, spool: *sas.engine.work.Spool) !void {
    var writer = try output.Writer.open(budget, io, target, ds);
    defer writer.deinit(io);
    const a = budget.allocator();
    const raw = try a.alloc(u8, spool.width);
    defer a.free(raw);
    var rows = sas.engine.work.SpoolRows{ .spool = spool };
    while (try rows.nextRawInto(raw)) try writer.writeRawRow(raw);
    if (writer.rows_written != spool.rows) return error.IncompleteRead;
    try writer.finish(true);
}
