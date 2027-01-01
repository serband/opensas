//! Scalar calls eligible for the bounded planners. The evaluator still owns
//! arguments, conversion, diagnostics and evaluation. SQL binds CASE and
//! aggregate syntax separately before asking about scalar calls.
const std = @import("std");
const sas = @import("sas");
const eq = std.ascii.eqlIgnoreCase;

pub const Context = enum { data_row, data_where, retain_init, sql_row, sql_group };
pub const Rule = struct {
    result: enum { numeric, character, like_argument },
    // Stateful calls must retain their original AST call site. A predicate
    // evaluated during lookahead must never advance a queue.
    queue_depth: ?usize = null,
};

pub fn lookup(name: []const u8, context: Context) ?Rule {
    const data = switch (context) {
        .data_row, .data_where, .retain_init => true,
        .sql_row, .sql_group => false,
    };
    const number = Rule{ .result = .numeric };
    const character = Rule{ .result = .character };
    for ([_][]const u8{ "abs", "ceil", "floor", "int", "missing", "mod", "round", "sqrt", "length" }) |n|
        if (eq(name, n)) return number;
    for ([_][]const u8{ "lowcase", "strip", "upcase" }) |n|
        if (eq(name, n)) return character;

    if (context != .sql_group) {
        for ([_][]const u8{ "max", "mean", "min", "sum" }) |n|
            if (eq(name, n)) return number;
        if (eq(name, "substr")) return character;
    }
    if (!data) {
        if (eq(name, "index") or eq(name, "like")) return number;
        if (eq(name, "trim") or (context == .sql_row and eq(name, "substrn"))) return character;
    } else if (eq(name, "__assignc")) {
        return character; // parser-generated assignment to a declared width
    }
    if (context == .data_row) {
        if (sas.functions.queueDepth(name, "lag")) |n| return .{ .result = .like_argument, .queue_depth = n };
        if (sas.functions.queueDepth(name, "dif")) |n| return .{ .result = .numeric, .queue_depth = n };
    }
    return null;
}

test "scalar eligibility preserves the distinct DATA, SQL and grouped SQL contexts" {
    const t = std.testing;
    for ([_]Context{ .data_row, .data_where, .retain_init, .sql_row, .sql_group }) |ctx| {
        const sql = ctx == .sql_row or ctx == .sql_group;
        for ([_][]const u8{ "abs", "CEIL", "floor", "int", "missing", "mod", "round", "sqrt", "length" }) |name|
            try t.expect(lookup(name, ctx).?.result == .numeric);
        for ([_][]const u8{ "lowcase", "strip", "UpCase" }) |name|
            try t.expect(lookup(name, ctx).?.result == .character);
        for ([_][]const u8{ "max", "mean", "min", "sum", "substr" }) |name|
            try t.expectEqual(ctx != .sql_group, lookup(name, ctx) != null);
        for ([_][]const u8{ "trim", "index", "like" }) |name|
            try t.expectEqual(sql, lookup(name, ctx) != null);
        try t.expectEqual(ctx == .sql_row, lookup("substrn", ctx) != null);
        try t.expectEqual(!sql, lookup("__assignc", ctx) != null);
        for ([_][]const u8{ "lag", "LAG12", "dif", "Dif2" }) |name|
            try t.expectEqual(ctx == .data_row, lookup(name, ctx) != null);
        for ([_][]const u8{ "lag0", "different", "lagx", "rand", "unknown" }) |name|
            try t.expect(lookup(name, ctx) == null);
    }
    try t.expectEqual(12, lookup("lag12", .data_row).?.queue_depth.?);
    try t.expect(lookup("lag", .data_row).?.result == .like_argument);
    try t.expect(lookup("dif", .data_row).?.result == .numeric);
}
