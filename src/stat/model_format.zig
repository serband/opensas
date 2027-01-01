//! Freeze just the VALUE definition used by a CLASS store. The definition,
//! its lookup index and all strings have the dictionary's lifetime.
const std = @import("std");
const fmt = @import("../format.zig");
const Dictionary = @import("class_levels.zig").Dictionary;
const wire = @import("model_store.zig");

fn validEndpoint(lo: f64, hi: f64) bool {
    if (std.math.isNan(lo) or std.math.isNan(hi))
        return @as(u64, @bitCast(lo)) == @as(u64, @bitCast(hi));
    return lo <= hi;
}

fn supported(uf: fmt.UserFmt) bool {
    if (uf.is_picture or !std.math.isFinite(uf.fuzz) or uf.fuzz < 0 or
        uf.default_w > 32767 or uf.min_w > 32767 or uf.max_w > 32767) return false;
    for (uf.entries) |e| {
        if (e.nested or e.label.len > 32767 or e.skey.len > 32767 or e.skey_hi.len > 32767) return false;
        if (!uf.is_char and !e.is_other and !validEndpoint(e.lo, e.hi)) return false;
    }
    return true;
}

pub fn capture(dict: *Dictionary) !void {
    const spec = fmt.parseSpec(dict.column.format orelse return);
    if (spec.name.len == 0) return;
    const char = dict.column.type == .char;
    for (fmt.userFormats()) |uf| {
        if (!std.ascii.eqlIgnoreCase(uf.name, spec.name)) continue;
        if (uf.is_char != spec.is_char and !(uf.is_char and char)) continue;
        if (uf.is_char != char or spec.w > 32767 or spec.d > 32767 or !supported(uf)) {
            dict.session_only = true;
            return;
        }
        const a = dict.storage.allocator();
        var snapshot = uf;
        snapshot.name = spec.name;
        const entries = try a.dupe(fmt.UserFmtEntry, uf.entries);
        for (entries) |*e| {
            e.label = try a.dupe(u8, e.label);
            e.skey = try a.dupe(u8, e.skey);
            e.skey_hi = try a.dupe(u8, e.skey_hi);
            e.prefix = "";
        }
        snapshot.entries = entries;
        dict.bound = try fmt.BoundValue.init(a, spec, snapshot);
        return;
    }
}

pub fn write(out: *wire.Output, bound: ?*const fmt.BoundValue) !void {
    try out.flag(bound != null);
    const uf = (bound orelse return).definition;
    try out.number(uf.fuzz);
    try out.count(uf.default_w);
    try out.count(uf.min_w);
    try out.count(uf.max_w);
    try out.count(uf.entries.len);
    for (uf.entries) |e| {
        try out.flag(e.is_other);
        try out.flag(e.lo_excl);
        try out.flag(e.hi_excl);
        if (uf.is_char) {
            try out.string(e.skey);
            try out.string(e.skey_hi);
        } else {
            // A missing-code endpoint is identified by its NaN payload.
            try out.bits(@bitCast(e.lo));
            try out.bits(@bitCast(e.hi));
        }
        try out.string(e.label);
    }
}

pub fn read(input: *wire.Input, dict: *Dictionary) !void {
    if (!try input.flag()) return;
    const spec = fmt.parseSpec(dict.column.format orelse return error.CorruptStore);
    if (spec.name.len == 0 or (spec.is_char and dict.column.type != .char)) return error.CorruptStore;
    const a = dict.storage.allocator();
    var uf = fmt.UserFmt{ .name = spec.name, .is_char = dict.column.type == .char, .entries = &.{} };
    uf.fuzz = try input.number();
    uf.default_w = try input.count();
    uf.min_w = try input.count();
    uf.max_w = try input.count();
    if (!supported(uf)) return error.CorruptStore;
    const entries = try a.alloc(fmt.UserFmtEntry, try input.length(27));
    for (entries) |*e| {
        e.* = .{ .label = "" };
        e.is_other = try input.flag();
        e.lo_excl = try input.flag();
        e.hi_excl = try input.flag();
        if (uf.is_char) {
            e.skey = try input.string(a);
            e.skey_hi = try input.string(a);
        } else {
            e.lo = @bitCast(try input.bits());
            e.hi = @bitCast(try input.bits());
        }
        e.label = try input.string(a);
    }
    uf.entries = entries;
    if (!supported(uf)) return error.CorruptStore;
    dict.bound = try fmt.BoundValue.init(a, spec, uf);
}
