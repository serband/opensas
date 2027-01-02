//! Versioned OpenSAS fitted models. Stream fixed-endian data and a SHA-256
//! trailer. Restore all pointers from validated sizes, never process addresses.
const std = @import("std");
const cancel = @import("../engine/cancel.zig");
const Model = @import("fitted_model.zig").Model;
const design = @import("design_reader.zig");
const Factor = @import("model_inference.zig").Factor;
const Budget = @import("../engine/budget.zig").Budget;
const Information = @import("sparse_information.zig").Information;
const schema = @import("model_store_schema.zig");
const Sha = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;
const magic = "OpenSASFit";
// Version 2 adds the identities of dropped columns after a deficient
// sparse factor. Full-rank and least-squares payloads are unchanged.
// Version 3 records the fixed offset mapping and extended GLM families.
// Version 4 adds the logistic penalty. Use earlier revisions for
// unchanged payloads so older readers can still score ordinary fits.
// Version 5 prefixes the original fit revision and extends the schema
// with optional per-dictionary VALUE definitions and margin summaries.
const version = 5;

pub fn save(model: *Model, io: std.Io, dir: std.Io.Dir, path: []const u8, replace: bool) !void {
    var file = try dir.createFileAtomic(io, path, .{ .replace = replace });
    defer file.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.file.writerStreaming(io, &buffer);
    var out = Output{ .w = &writer.interface };
    try out.bytes(magic);
    const extended = model.fit.firth_penalty != null or model.encoding.plan.offset != null or model.fit.alpha_se != null or switch (model.fit.family) {
        .poisson_identity, .gamma_inverse, .gaussian_log => true,
        else => false,
    };
    const base: u8 = if (model.fit.firth_penalty != null) 4 else if (extended) 3 else 2;
    const portable = model.summary != null or schema.hasFormats(model.encoding.plan);
    if (portable) try out.byte(version);
    try out.byte(base);
    try writeFit(&out, &model.fit);
    if (model.fit.firth_penalty) |penalty| try out.number(penalty);
    if (model.fit.alpha_se) |se| {
        try out.number(se);
        for (model.fit.factor.?.sparse.joint) |u| try out.number(u);
    }
    try schema.write(&out, model, extended, portable);
    if (portable) {
        try out.flag(model.summary != null);
        if (model.summary) |summary| try summary.write(&out);
    }
    var digest: [32]u8 = undefined;
    out.hash.final(&digest);
    try out.w.writeAll(&digest);
    try out.w.flush();
    try cancel.check(.model_publish);
    if (replace) try file.replace(io) else try file.link(io);
}

pub fn restore(budget: *Budget, io: std.Io, dir: std.Io.Dir, path: []const u8) !Model {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    const size = try file.length(io);
    if (size < magic.len + 33) return error.CorruptStore;
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    var input = Input{ .r = &reader.interface, .remaining = size - 32 };
    var prefix: [magic.len]u8 = undefined;
    try input.bytes(&prefix);
    if (!std.mem.eql(u8, &prefix, magic)) return error.IncompatibleStore;
    const revision = try input.byte();
    if (revision < 1 or revision > version) return error.VersionMismatch;
    const portable = revision == version;
    const base = if (portable) try input.byte() else revision;
    if (portable and (base < 2 or base > 4)) return error.CorruptStore;
    var fit = try readFit(&input, budget.allocator(), base);
    // readModel takes ownership only on success.
    var result = schema.readModel(&input, budget, io, fit, base >= 3, portable) catch |err| {
        fit.deinit();
        return err;
    };
    errdefer result.deinit();
    if (portable and try input.flag())
        result.summary = try @import("model_margins.zig").Summary.read(&input, result.storage.allocator(), result.encoding.plan);
    if (input.remaining != 0) return error.CorruptStore;
    var actual: [32]u8 = undefined;
    var expected: [32]u8 = undefined;
    input.hash.final(&actual);
    try input.r.readSliceAll(&expected);
    if (!std.mem.eql(u8, &actual, &expected)) return error.CorruptStore;
    return result;
}

pub const Output = struct {
    w: *std.Io.Writer,
    hash: Sha = Sha.init(.{}),

    pub fn bytes(self: *Output, data: []const u8) !void {
        try cancel.check(.model_write);
        self.hash.update(data);
        try self.w.writeAll(data);
    }
    pub fn byte(self: *Output, v: u8) !void {
        try self.bytes(&.{v});
    }
    pub fn flag(self: *Output, v: bool) !void {
        try self.byte(@intFromBool(v));
    }
    pub fn bits(self: *Output, x: u64) !void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, x, .little);
        try self.bytes(&buf);
    }
    pub fn count(self: *Output, x: usize) !void {
        try self.bits(x);
    }
    pub fn string(self: *Output, s: []const u8) !void {
        try self.count(s.len);
        try self.bytes(s);
    }
    pub fn number(self: *Output, x: f64) !void {
        if (!std.math.isFinite(x)) return error.InvalidModel;
        try self.bits(@bitCast(x));
    }
    fn optional(self: *Output, x: ?f64) !void {
        try self.flag(x != null);
        if (x) |v| try self.number(v);
    }
};

pub const Input = struct {
    r: *std.Io.Reader,
    hash: Sha = Sha.init(.{}),
    remaining: u64,

    pub fn bytes(self: *Input, dest: []u8) !void {
        try cancel.check(.model_read);
        if (dest.len > self.remaining) return error.CorruptStore;
        try self.r.readSliceAll(dest);
        self.remaining -= dest.len;
        self.hash.update(dest);
    }
    pub fn byte(self: *Input) !u8 {
        var buf: [1]u8 = undefined;
        try self.bytes(&buf);
        return buf[0];
    }
    pub fn flag(self: *Input) !bool {
        return switch (try self.byte()) {
            0 => false,
            1 => true,
            else => error.CorruptStore,
        };
    }
    pub fn bits(self: *Input) !u64 {
        var buf: [8]u8 = undefined;
        try self.bytes(&buf);
        return std.mem.readInt(u64, &buf, .little);
    }
    pub fn count(self: *Input) !usize {
        return std.math.cast(usize, try self.bits()) orelse error.CorruptStore;
    }
    /// Bound every variable allocation by remaining encoded bytes first.
    pub fn length(self: *Input, stride: usize) !usize {
        const n = try self.count();
        if (n > self.remaining / stride) return error.CorruptStore;
        return n;
    }
    pub fn index(self: *Input, n: usize) !usize {
        const i = try self.count();
        if (i >= n) return error.CorruptStore;
        return i;
    }
    pub fn string(self: *Input, a: Allocator) ![]const u8 {
        const n = try self.length(1);
        if (n > 32767) return error.CorruptStore;
        const data = try a.alloc(u8, n);
        errdefer a.free(data);
        try self.bytes(data);
        return data;
    }
    pub fn number(self: *Input) !f64 {
        const x: f64 = @bitCast(try self.bits());
        if (!std.math.isFinite(x)) return error.CorruptStore;
        return x;
    }
    fn nonnegative(self: *Input) !f64 {
        const x = try self.number();
        if (x < 0) return error.CorruptStore;
        return x;
    }
    fn positive(self: *Input) !f64 {
        const x = try self.number();
        if (!(x > 0)) return error.CorruptStore;
        return x;
    }
    fn optional(self: *Input) !?f64 {
        return if (try self.flag()) try self.number() else null;
    }
};

fn writeFit(out: *Output, fit: *const design.Fit) !void {
    try out.count(fit.beta.len);
    try out.count(fit.rank);
    try out.count(fit.rows);
    try out.number(fit.n);
    try out.count(fit.iterations);
    try out.number(fit.dispersion);
    try out.flag(fit.information == .observed);
    try out.byte(switch (fit.family) {
        .gaussian_identity => 0,
        .binomial_logit => 1,
        .poisson_log => 2,
        .gamma_log => 3,
        .inverse_gaussian_log => 4,
        .negative_binomial_log => 5,
        .poisson_identity => 6,
        .gamma_inverse => 7,
        .gaussian_log => 8,
    });
    if (fit.family == .negative_binomial_log) try out.number(fit.family.negative_binomial_log);
    if (fit.family == .binomial_logit) try out.number(fit.trials.?);
    try out.flag(fit.criterion == .sse);
    switch (fit.criterion) {
        .sse => |sse| try out.number(sse),
        .pearson => |chi| {
            try out.number(chi);
            try out.number(fit.deviance.?);
        },
    }
    try out.flag(fit.likelihood != null);
    if (fit.likelihood) |ll| {
        try out.optional(ll.log_likelihood);
        try out.number(ll.unscaled);
        try out.number(ll.full);
        try out.flag(ll.scale_estimated);
    }
    for (fit.beta, fit.aliased, fit.se) |b, alias, se| {
        try out.number(b);
        try out.flag(alias);
        if (!alias) try out.number(se);
    }
    switch (fit.factor orelse return error.CovarianceUnavailable) {
        .qr => |qr| {
            for (qr.scales) |s| try out.number(s);
            for (qr.r) |v| try out.number(v);
        },
        .sparse => |info| {
            if (fit.rank + info.dependencies.len != fit.beta.len) return error.SchemaMismatch;
            for (info.diagonal, info.lower) |d, list| {
                try out.number(d);
                try out.count(list.items.len);
                for (list.items) |e| {
                    try out.count(e.column);
                    try out.number(e.value);
                }
            }
            for (info.scales) |scale| try out.number(scale);
            for (info.dependencies) |d| {
                try out.count(d.coefficients.items.len);
                for (d.coefficients.items) |e| {
                    try out.count(e.column);
                    try out.number(e.value);
                }
            }
        },
    }
}

fn readFit(input: *Input, a: Allocator, revision: u8) !design.Fit {
    const p = try input.length(17);
    if (p == 0) return error.CorruptStore;
    var fit = try design.Fit.init(a, p);
    errdefer fit.deinit();
    fit.rank = try input.count();
    fit.rows = try input.count();
    fit.n = try input.positive();
    if (fit.rank > p or fit.rank > fit.rows or fit.rows == 0 or fit.n < @as(f64, @floatFromInt(fit.rows)) or @trunc(fit.n) != fit.n) return error.CorruptStore;
    fit.iterations = try input.count();
    fit.dispersion = try input.nonnegative();
    fit.information = if (try input.flag()) .observed else .expected;
    fit.family = switch (try input.byte()) {
        0 => .gaussian_identity,
        1 => .binomial_logit,
        2 => .poisson_log,
        3 => .gamma_log,
        4 => .inverse_gaussian_log,
        5 => .{ .negative_binomial_log = try input.positive() },
        6 => if (revision >= 3) .poisson_identity else return error.CorruptStore,
        7 => if (revision >= 3) .gamma_inverse else return error.CorruptStore,
        8 => if (revision >= 3) .gaussian_log else return error.CorruptStore,
        else => return error.CorruptStore,
    };
    if (fit.family == .binomial_logit) {
        fit.trials = try input.positive();
        if (fit.trials.? < fit.n or @trunc(fit.trials.?) != fit.trials.?) return error.CorruptStore;
    }
    if (try input.flag()) {
        if (fit.family != .gaussian_identity or fit.n <= @as(f64, @floatFromInt(fit.rank))) return error.CorruptStore;
        fit.criterion = .{ .sse = try input.nonnegative() };
    } else {
        if (fit.rank == 0 or (revision == 1 and fit.rank != p)) return error.CorruptStore;
        fit.criterion = .{ .pearson = try input.nonnegative() };
        fit.deviance = try input.nonnegative();
    }
    if (try input.flag()) fit.likelihood = .{
        .log_likelihood = try input.optional(),
        .unscaled = try input.number(),
        .full = try input.number(),
        .scale_estimated = try input.flag(),
    };
    var rank: usize = 0;
    for (fit.beta, fit.aliased, fit.se) |*b, *alias, *se| {
        b.* = try input.number();
        alias.* = try input.flag();
        if (alias.*) {
            if (b.* != 0) return error.CorruptStore;
        } else {
            se.* = try input.nonnegative();
            rank += 1;
        }
    }
    if (rank != fit.rank) return error.CorruptStore;
    fit.factor = if (fit.criterion == .sse) try readQr(input, &fit) else try readSparse(input, &fit);
    if (revision == 4) {
        if (fit.family != .binomial_logit or fit.rank != p or fit.dispersion != 1 or
            fit.likelihood == null or fit.likelihood.?.scale_estimated) return error.CorruptStore;
        fit.firth_penalty = try input.number();
    }
    if (fit.family == .negative_binomial_log and fit.likelihood != null and fit.likelihood.?.scale_estimated) {
        if (revision < 3 or fit.dispersion != 1) return error.CorruptStore;
        fit.alpha_se = try input.positive();
        if (fit.information == .observed) {
            const info = &fit.factor.?.sparse;
            info.joint = try a.alloc(f64, p);
            for (info.joint, fit.aliased) |*u, alias| {
                u.* = try input.number();
                if (alias and u.* != 0) return error.CorruptStore;
            }
        }
    }
    return fit;
}

fn readQr(input: *Input, fit: *const design.Fit) !Factor {
    const a = fit.a;
    const p = fit.beta.len;
    const cells = try std.math.mul(usize, p, fit.rank);
    if (cells > input.remaining / 8) return error.CorruptStore;
    const scales = try a.alloc(f64, p);
    errdefer a.free(scales);
    const active = try a.alloc(usize, fit.rank);
    errdefer a.free(active);
    const r = try a.alloc(f64, cells);
    errdefer a.free(r);
    for (scales) |*s| s.* = try input.positive();
    for (r) |*v| v.* = try input.number();
    var k: usize = 0;
    for (fit.aliased, 0..) |alias, j| {
        if (!alias) {
            if (r[k * p + j] == 0) return error.CorruptStore;
            active[k] = j;
            k += 1;
        }
    }
    return .{ .qr = .{ .r = r, .active = active, .scales = scales } };
}

fn readSparse(input: *Input, fit: *design.Fit) !Factor {
    var info = try Information.init(fit.a, fit.beta.len);
    errdefer info.deinit();
    for (info.diagonal, info.lower, 0..) |*d, *list, i| {
        d.* = try input.positive();
        const n = try input.length(16);
        if (n > i or (fit.aliased[i] and (n != 0 or d.* != 1))) return error.CorruptStore;
        try list.ensureTotalCapacityPrecise(fit.a, n);
        for (0..n) |j| {
            const col = try input.index(i);
            if (fit.aliased[col] or (j != 0 and col <= list.items[j - 1].column)) return error.CorruptStore;
            list.appendAssumeCapacity(.{ .column = col, .value = try input.number() });
        }
        info.stored += n;
    }
    try info.initDependencies(fit.beta.len - fit.rank);
    for (info.scales) |*scale| scale.* = try input.positive();
    var used: usize = 0;
    for (fit.aliased, 0..) |alias, i| {
        if (!alias) continue;
        const d = &info.dependencies[used];
        used += 1;
        d.column = i;
        const n = try input.length(16);
        if (n > i) return error.CorruptStore;
        try d.coefficients.ensureTotalCapacityPrecise(fit.a, n);
        for (0..n) |j| {
            const col = try input.index(i);
            if (fit.aliased[col] or (j != 0 and col <= d.coefficients.items[j - 1].column)) return error.CorruptStore;
            d.coefficients.appendAssumeCapacity(.{ .column = col, .value = try input.number() });
        }
    }
    fit.information_entries = info.stored;
    return .{ .sparse = info };
}
