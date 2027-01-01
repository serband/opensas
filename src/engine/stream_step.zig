//! Native DATA step adapter. Only the two row boundaries are replaced.
//! The existing executor still compiles the schema and runs the SAS program.
const std = @import("std");
const sas = @import("sas");
const Error = sas.diag.Error;
const Dataset = sas.dataset.Dataset;
const Pdv = sas.pdv.Pdv;
const Token = sas.lexer.Token;
const eqi = std.ascii.eqlIgnoreCase;

/// Check spelling as well as the AST. The parser can lower unsupported
/// instructions to inert nodes, and SET options need their own read rules.
pub fn sourceName(body: []const Token) ?[]const u8 {
    var name: ?[]const u8 = null;
    for (body, 0..) |t, i| {
        if (i > 0 and body[i - 1].tag != .semicolon) continue;
        if (t.tag == .semicolon or t.tag == .eof) continue;
        if (t.tag != .name) return null;
        if (i + 1 < body.len and (body[i + 1].tag == .eq or body[i + 1].tag == .plus)) continue;
        if (eqi(t.text, "set")) {
            if (name != null or i + 2 >= body.len or body[i + 1].tag != .name) return null;
            var j = i + 2;
            while (j < body.len and body[j].tag != .semicolon) : (j += 3) {
                if (j + 2 >= body.len or (!eqi(body[j].text, "end") and !eqi(body[j].text, "nobs")) or
                    body[j + 1].tag != .eq or body[j + 2].tag != .name) return null;
            }
            if (j == body.len) return null;
            name = body[i + 1].text;
            continue;
        }
        for ([_][]const u8{ "if", "else", "do", "end", "by", "put", "putlog", "output", "delete", "keep", "drop", "rename", "retain", "length", "label", "format", "informat", "where", "run" }) |keyword| {
            if (eqi(t.text, keyword)) break;
        } else return null;
    }
    return name;
}

// Stateful queues run only inside the ordered program, never while
// looking ahead for a WHERE match or initializing a retained variable.
fn local(e: *const sas.ast.Expr, queues: bool) bool {
    switch (e.*) {
        .num, .str, .missing, .variable => return true,
        .array_ref => return false,
        .unary => |u| return local(u.operand, queues),
        .binary => |b| return local(b.lhs, queues) and local(b.rhs, queues),
        .call => |c| {
            for (c.args) |*arg| if (!local(arg, queues)) return false;
            if (queues and (sas.functions.queueDepth(c.name, "lag") != null or sas.functions.queueDepth(c.name, "dif") != null)) return true;
            for ([_][]const u8{ "abs", "ceil", "floor", "int", "max", "mean", "min", "missing", "mod", "round", "sqrt", "sum", "length", "lowcase", "strip", "substr", "upcase", "__assignc" }) |name| {
                if (eqi(c.name, name)) return true;
            }
            return false;
        },
    }
}

fn allowed(s: sas.ast.Stmt) bool {
    return switch (s) {
        .assign => |x| local(x.value, true),
        .if_ => |x| local(x.cond, true) and (x.then_branch == null or allowed(x.then_branch.?.*)) and
            (x.else_branch == null or allowed(x.else_branch.?.*)),
        .do_ => |block| blk: {
            if (block.header != .simple) break :blk false;
            for (block.body) |stmt| if (!allowed(stmt)) break :blk false;
            break :blk true;
        },
        .put => |items| blk: {
            for (items) |item| switch (item) {
                .array_elem, .hold => break :blk false,
                .col_expr => |e| if (!local(e, true)) break :blk false,
                else => {},
            };
            break :blk true;
        },
        .output => |names| names.len == 0,
        .delete, .null_stmt => true,
        else => false,
    };
}

pub fn supported(program: sas.ast.Program, name: []const u8) bool {
    var seen = false;
    for (program) |s| switch (s) {
        .set => |names| {
            if (seen or names.len == 0 or !eqi(name, names[0])) return false;
            for (names[1..]) |opt| if (!std.mem.startsWith(u8, opt, "\x00end=") and !std.mem.startsWith(u8, opt, "\x00nobs=")) return false;
            seen = true;
        },
        .where_ => |e| if (!local(e, false)) return false,
        .retain => |items| for (items) |item| {
            if (item.init) |v| if (!local(v, false)) return false;
        },
        .by, .length_pos, .drop, .keep, .rename, .format, .informat, .null_stmt => {},
        else => if (!seen or !allowed(s)) return false,
    };
    return seen;
}

const batch = sas.engine.batch;
pub const Result = struct { rows_in: usize, rows_out: usize, batches: usize, selected: usize };

const Transfer = struct {
    io: std.Io,
    d: *sas.diag.Diagnostics,
    input: batch.Rows,
    allocator: std.mem.Allocator,
    cells: []sas.Value,
    filter: Pdv,
    scratch: std.heap.ArenaAllocator,
    target: ?sas.engine.output.Target,
    budget: *sas.engine.Budget,
    writer: ?sas.engine.output.Writer = null,
    raw: []u8 = &.{},
    selected: usize = 0,
    rows: usize = 0,
    checked: usize,
    declined: bool = false,

    fn problem(self: *Transfer, e: anyerror) Error {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return self.d.fail(error.ExecError, 0, "Streaming DATA step failed ({t})", .{e});
    }

    fn next(ctx: *anyopaque, predicate: ?*const sas.ast.Expr) Error!?[]const sas.Value {
        const self: *Transfer = @ptrCast(@alignCast(ctx));
        // Scan only new diagnostics. Re-reading the entire log at each
        // SET makes repeated conversion notes quadratic.
        if (self.d.errSince(self.checked)) return null;
        self.checked = self.d.count();
        while (self.input.nextValues(self.cells) catch |e| return self.problem(e)) {
            self.rows += 1;
            const expr = predicate orelse {
                self.selected += 1;
                return self.cells;
            };
            // WHERE sees only the incoming observation. Rejected rows do
            // not advance _N_ or accumulate temporary strings in the PDV.
            _ = self.scratch.reset(.retain_capacity);
            for (self.cells, 0..) |cell, i| try self.filter.setAt(i, cell);
            var ev = sas.eval.Evaluator{ .arena = self.scratch.allocator(), .pdv = &self.filter, .diags = self.d, .call_fn = &sas.functions.dispatch };
            if ((try ev.eval(expr)).whereTruthy()) {
                self.selected += 1;
                return self.cells;
            }
        }
        return null;
    }

    fn start(self: *Transfer, ds: *const Dataset) Error!void {
        if (self.writer != null) return;
        // The ordinary writer infers an unknown width from all observations.
        // Decline before opening a temporary output, never truncate a value.
        self.declined = ds.columns.items.len == 0;
        for (ds.columns.items) |c| {
            if (c.type == .char and (c.len orelse 0) == 0) self.declined = true;
        }
        if (self.declined) return error.ExecError;
        self.writer = sas.engine.output.Writer.open(self.budget, self.io, self.target.?, ds) catch |e| return self.problem(e);
        self.raw = try self.allocator.alloc(u8, self.writer.?.width);
    }

    fn append(ctx: *anyopaque, ds: *const Dataset, pdv: *const Pdv, names: []const []const u8) Error!void {
        const self: *Transfer = @ptrCast(@alignCast(ctx));
        if (self.target == null) return;
        try self.start(ds);
        sas.engine.work.pack(ds, pdv, names, self.raw) catch |e| return self.problem(e);
        self.writer.?.writeRawRow(self.raw) catch |e| return self.problem(e);
    }
};

pub fn run(a: std.mem.Allocator, io: std.Io, d: *sas.diag.Diagnostics, source: batch.Source, input: *Dataset, out: *Dataset, target: ?sas.engine.output.Target, program: sas.ast.Program, declared: []const sas.exec.DeclVar, budget: *sas.engine.Budget) (Error || error{Fallback})!?Result {
    var lib = sas.exec.Library.init(a);
    lib.diags = d;
    try lib.putInput(input.name, input);
    var pdv = Pdv.init(a);
    var ev = sas.eval.Evaluator{ .arena = a, .pdv = &pdv, .diags = d, .call_fn = &sas.functions.dispatch };
    var ex = sas.exec.Executor.init(a, &pdv, d, &ev, &lib);
    ex.declared = declared;
    const alloc = budget.allocator();
    const columns = try alloc.alloc(usize, input.columns.items.len);
    defer alloc.free(columns);
    for (columns, 0..) |*col, i| col.* = i;
    const schema = batch.fileSchema(alloc, source, columns) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return d.fail(error.ExecError, 0, "DATA step input schema failed ({t})", .{e});
    };
    defer alloc.free(schema);
    var scan = batch.Scan.open(budget, source, .{ .columns = columns, .schema = schema }, .all, 1024) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        if (e == error.MemoryBudgetTooSmall) return d.fail(error.ExecError, 0, "MEMSIZE={d} is too small for DATA step batches", .{budget.limit});
        return d.fail(error.ExecError, 0, "DATA step scan failed ({t})", .{e});
    };
    defer scan.batch.deinit();
    var tx = Transfer{
        .io = io,
        .d = d,
        .input = .{ .scan = &scan },
        .allocator = alloc,
        .cells = try alloc.alloc(sas.Value, input.columns.items.len),
        .filter = Pdv.init(a),
        .scratch = std.heap.ArenaAllocator.init(alloc),
        .target = target,
        .budget = budget,
        .checked = d.count(),
    };
    defer alloc.free(tx.cells);
    defer alloc.free(tx.raw);
    defer tx.scratch.deinit();
    defer if (tx.writer) |*w| w.deinit(io);
    for (input.columns.items, 0..) |c, i| {
        if (try tx.filter.define(c.name, c.type) != i) return tx.problem(error.DuplicateColumn);
        if (c.len) |len| tx.filter.vars.items[i].len = len;
    }
    ev.queue_allocator = alloc;
    defer {
        var queues = ev.lag.valueIterator();
        while (queues.next()) |q| {
            for (q.items) |v| if (v == .str) alloc.free(v.str);
            q.deinit(alloc);
        }
    }
    ex.nobs_total = source.count();
    ex.stream = .{ .scratch = alloc, .context = &tx, .next = Transfer.next, .append = Transfer.append };
    d.beginPut(&ex.log);
    ex.run(program, out) catch |e| {
        d.endPut() catch {};
        if (tx.declined) return error.Fallback;
        return e;
    };
    try d.endPut();
    if (d.hasStepErrors()) return null;
    if (tx.rows != source.count()) return tx.problem(error.IncompleteRead);
    std.debug.assert(input.rowCount() == 0 and out.rowCount() == 0);
    if (target == null) return .{ .rows_in = tx.rows, .rows_out = 0, .batches = scan.batches, .selected = tx.selected };
    // An empty result still has its full descriptor.
    tx.start(out) catch |e| {
        if (tx.declined) return error.Fallback;
        return e;
    };
    tx.writer.?.finish(false) catch |e| return tx.problem(e);
    return .{ .rows_in = tx.rows, .rows_out = tx.writer.?.rows_written, .batches = scan.batches, .selected = tx.selected };
}
