//! Lower single-key grouped SQL and silent NWAY MEANS/SUMMARY into a
//! procedure-independent plan. Everything else stays with the interpreter.
const std = @import("std");
const sas = @import("sas");
const agg = sas.engine.aggregate;
const ct = sas.engine.column_table;
const Token = sas.lexer.Token;
const Dataset = sas.dataset.Dataset;
const eq = std.ascii.eqlIgnoreCase;

fn keyword(t: Token, word: []const u8) bool {
    return t.tag == .name and eq(t.text, word);
}

fn column(t: Token) bool {
    if (t.tag != .name or t.text.len == 0 or t.text.len > 32) return false;
    for (t.text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return !eq(t.text, "_all_") and !eq(t.text, "_numeric_") and !eq(t.text, "_character_");
}

const Field = struct { stat: agg.Stat, name: []const u8 };

pub const Request = struct {
    input: []const u8 = "",
    output: []const u8 = "",
    key: []const u8 = "",
    measure: []const u8 = "",
    missing: bool = false,
    sql: bool = false,
    fields: [8]Field = undefined,
    count: usize = 0,

    /// One CREATE TABLE with a bare group key and named aggregates.
    /// Reject the entire step on extra clauses or statements before I/O.
    fn parseSql(t: []const Token) ?Request {
        var i: usize = 2;
        if (i < t.len and keyword(t[i], "noprint")) i += 1;
        if (i + 6 >= t.len or t[i].tag != .semicolon or !keyword(t[i + 1], "create") or
            !keyword(t[i + 2], "table") or t[i + 3].tag != .name or !keyword(t[i + 4], "as") or
            !keyword(t[i + 5], "select") or !column(t[i + 6])) return null;
        var q = Request{ .sql = true, .missing = true, .output = t[i + 3].text, .key = t[i + 6].text };
        i += 7;
        while (i < t.len and t[i].tag == .comma) : (i += 7) {
            if (i + 6 >= t.len or q.count >= q.fields.len or t[i + 2].tag != .lparen or
                t[i + 4].tag != .rparen or !keyword(t[i + 5], "as") or !column(t[i + 6])) return null;
            const f = t[i + 1];
            const arg = t[i + 3];
            const alias = t[i + 6].text;
            if (eq(alias, q.key)) return null;
            for (q.fields[0..q.count]) |field| if (eq(field.name, alias)) return null;
            const stat: agg.Stat = if (arg.tag == .star and keyword(f, "count")) .frequency else blk: {
                if (!column(arg) or (q.measure.len > 0 and !eq(q.measure, arg.text))) return null;
                q.measure = arg.text;
                if (keyword(f, "count") or keyword(f, "freq")) break :blk .n;
                if (keyword(f, "avg")) break :blk .mean;
                for ([_]agg.Stat{ .n, .nmiss, .sum, .min, .max, .mean }) |st|
                    if (keyword(f, @tagName(st))) break :blk st;
                return null;
            };
            q.fields[q.count] = .{ .stat = stat, .name = alias };
            q.count += 1;
        }
        if (q.count == 0 or i + 5 >= t.len or !keyword(t[i], "from") or t[i + 1].tag != .name or !keyword(t[i + 2], "group") or
            !keyword(t[i + 3], "by") or !keyword(t[i + 4], q.key)) return null;
        q.input = t[i + 1].text;
        if (eq(q.input, q.output)) return null;
        i += 5;
        if (i + 2 < t.len and keyword(t[i], "order") and keyword(t[i + 1], "by") and keyword(t[i + 2], q.key)) {
            i += 3;
            if (i < t.len and keyword(t[i], "asc")) i += 1;
        }
        if (i == t.len or t[i].tag != .semicolon) return null;
        i += 1;
        if (i < t.len and keyword(t[i], "quit")) i += 1;
        for (t[i..]) |tok| if (tok.tag != .semicolon and tok.tag != .eof) return null;
        return q;
    }

    /// Whitelist the complete shape before opening a file. The ordinary
    /// procedure still resolves all column attributes and output names.
    pub fn parse(t: []const Token) ?Request {
        if (t.len >= 3 and keyword(t[0], "proc") and keyword(t[1], "sql")) return parseSql(t);
        if (t.len < 3 or !keyword(t[0], "proc") or !(keyword(t[1], "means") or keyword(t[1], "summary"))) return null;
        var q = Request{};
        var nway = false;
        var silent = keyword(t[1], "summary");
        var i: usize = 2;
        while (i < t.len and t[i].tag != .semicolon) : (i += 1) {
            if (keyword(t[i], "nway")) {
                nway = true;
            } else if (keyword(t[i], "noprint")) {
                silent = true;
            } else if (keyword(t[i], "missing")) {
                q.missing = true;
            } else if (keyword(t[i], "data") and q.input.len == 0 and i + 2 < t.len and t[i + 1].tag == .eq and t[i + 2].tag == .name) {
                q.input = t[i + 2].text;
                i += 2;
            } else return null;
        }
        if (!nway or !silent or q.input.len == 0 or i == t.len) return null;
        i += 1;
        while (i < t.len and !keyword(t[i], "run") and t[i].tag != .eof) {
            if (t[i].tag == .semicolon) {
                i += 1;
                continue;
            }
            if (keyword(t[i], "output") and q.output.len == 0) {
                if (i + 3 >= t.len or !keyword(t[i + 1], "out") or t[i + 2].tag != .eq or t[i + 3].tag != .name) return null;
                q.output = t[i + 3].text;
                i += 4;
                while (i < t.len and t[i].tag != .semicolon) : (i += 3) {
                    if (q.count == q.fields.len or i + 2 >= t.len or t[i].tag != .name or t[i + 1].tag != .eq or !column(t[i + 2])) return null;
                    const stat = for ([_]agg.Stat{ .n, .nmiss, .sum, .min, .max, .mean }) |s| {
                        if (eq(t[i].text, @tagName(s))) break s;
                    } else return null;
                    q.fields[q.count] = .{ .stat = stat, .name = t[i + 2].text };
                    q.count += 1;
                }
                if (i == t.len or q.count == 0) return null;
                i += 1;
                continue;
            }
            if (i + 2 >= t.len or !column(t[i + 1]) or t[i + 2].tag != .semicolon) return null;
            if (keyword(t[i], "class") and q.key.len == 0) {
                q.key = t[i + 1].text;
            } else if (keyword(t[i], "var") and q.measure.len == 0) {
                q.measure = t[i + 1].text;
            } else return null;
            i += 3;
        }
        if (i < t.len and keyword(t[i], "run")) i += 1;
        for (t[i..]) |tok| if (tok.tag != .semicolon and tok.tag != .eof) return null;
        if (q.key.len == 0 or q.measure.len == 0 or q.output.len == 0 or eq(q.key, q.measure) or eq(q.input, q.output)) return null;
        return q;
    }

    pub fn bind(q: *const Request, a: std.mem.Allocator, descriptor: *Dataset, toks: []const Token) !?Bound {
        const plan = agg.Plan.bind(descriptor, q.key, if (q.measure.len == 0) null else q.measure, q.missing) orelse return null;
        // A format may merge several raw keys into one displayed class.
        if (descriptor.columns.items[plan.projection[0]].format != null) return null;
        std.debug.assert(descriptor.rowCount() == 0);
        if (q.sql) {
            const out = try a.create(Dataset);
            out.* = Dataset.init(a, q.output);
            _ = try out.addColumnLike(q.key, descriptor.columns.items[plan.projection[0]]);
            const keys = try a.alloc(sas.dataset.SortedKey, 1);
            keys[0] = .{ .name = out.columns.items[0].name, .desc = false };
            out.sorted_by = keys;
            out.sorted_nodupkey = true;
            for (q.fields[0..q.count]) |field| _ = try out.addColumn(field.name, .num);
            return .{ .plan = plan, .out = out, .fields = q.fields[0..q.count], .sql = true };
        }
        var scratch = sas.exec.Library.init(a);
        var diags = sas.diag.Diagnostics.init(a);
        scratch.diags = &diags;
        try scratch.putInput(q.input, descriptor);
        var listing: std.ArrayList(u8) = .empty;
        sas.proc.runMeans(.{ .arena = a, .lib = &scratch, .diags = &diags }, &listing, toks) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
        if (diags.count() != 0 or listing.items.len != 0) return null;
        const out = scratch.find(q.output) orelse return null;
        const cols = out.columns.items;
        if (out.rowCount() != 0 or cols.len != 3 + q.count or !eq(cols[0].name, q.key) or !eq(cols[1].name, "_type_") or !eq(cols[2].name, "_freq_")) return null;
        for (q.fields[0..q.count], cols[3..]) |f, c| if (!eq(f.name, c.name) or c.type != .num) return null;
        return .{ .plan = plan, .out = out, .fields = q.fields[0..q.count] };
    }
};

const Sink = struct {
    writer: *sas.engine.output.Writer,
    buf: []u8,
    sql: bool,
    fields: []const Field,

    pub fn emit(self: *Sink, key: []const u8, state: agg.Accumulator) !void {
        @memcpy(self.buf[0..key.len], key);
        var nums = self.buf[key.len..];
        if (!self.sql) {
            ct.writeF64(nums, 1); // One active CLASS in NWAY.
            ct.writeF64(nums[8..], state.get(.frequency));
            nums = nums[16..];
        }
        for (self.fields, 0..) |f, i| ct.writeF64(nums[i * 8 ..], if (self.sql) state.sqlValue(f.stat) else state.get(f.stat));
        try self.writer.writeRawRow(self.buf);
    }
};

pub const Bound = struct {
    plan: agg.Plan,
    sql: bool = false,
    out: *Dataset,
    fields: []const Field,

    pub fn execute(self: *const Bound, budget: *sas.engine.Budget, io: std.Io, source: sas.engine.batch.Source, target: sas.engine.output.Target) !agg.Metrics {
        const a = budget.allocator();
        var writer = try sas.engine.output.Writer.open(budget, io, target, self.out);
        defer writer.deinit(io);
        if (writer.width != self.plan.schema[0].width + 8 * self.fields.len + @as(usize, if (self.sql) 0 else 16)) return error.SchemaMismatch;
        const raw = try a.alloc(u8, writer.width);
        defer a.free(raw);
        var sink = Sink{ .writer = &writer, .buf = raw, .fields = self.fields, .sql = self.sql };
        const metrics = try self.plan.execute(budget, io, source, &sink);
        if (metrics.groups != writer.rows_written) return error.IncompleteWrite;
        try writer.finish(false);
        return metrics;
    }
};
