//! One simple-effect test and its own comparison family. The view
//! borrows the margins' scratch space. Use it serially with the parent.
const std = @import("std");
const margins = @import("model_margins.zig");
const adjust = @import("model_adjustments.zig");
const Test = @import("model_inference.zig").Test;
const Level = margins.Level;

pub const Slice = struct {
    view: margins.Margins,
    cells: []Level,
    levels: [][]const Level,

    /// Hold fixed factors constant, varying one or more other factors
    /// in caller-specified order. A null denominator inherits the model.
    pub fn init(table: *margins.Margins, fixed: []const Level, varying: []const []const Level, denominator: ?f64) !Slice {
        if (fixed.len == 0 or varying.len == 0 or varying[0].len == 0) return error.EmptyHypothesis;
        const a = table.inf.fit.a;
        var view = table.*;
        if (denominator) |df| view.inf.tests = try table.inf.fit.testsWithDenominator(table.alpha, df);
        const width = try std.math.add(usize, fixed.len, varying[0].len);
        const cells = try a.alloc(Level, try std.math.mul(usize, width, varying.len));
        errdefer a.free(cells);
        const levels = try a.alloc([]const Level, varying.len);
        errdefer a.free(levels);
        for (varying, 0..) |row, i| {
            if (row.len != varying[0].len) return error.InvalidSetting;
            for (row, varying[0]) |x, axis| if (x.column != axis.column) return error.InvalidSetting;
            for (varying[0..i]) |prior| {
                for (row, prior) |x, y| {
                    if (x.rank != y.rank) break;
                } else return error.InvalidSetting;
            }
            const target = cells[i * width ..][0..width];
            @memcpy(target[0..fixed.len], fixed);
            @memcpy(target[fixed.len..], row);
            try table.validateLevels(target);
            levels[i] = target;
        }
        return .{ .view = view, .cells = cells, .levels = levels };
    }

    pub fn deinit(self: *Slice) void {
        const a = self.view.inf.fit.a;
        a.free(self.cells);
        a.free(self.levels);
        self.* = undefined;
    }

    /// Estimable differences form equivalence classes. Link each
    /// setting to one earlier member if possible. The resulting forest
    /// spans every estimable pair without collecting a quadratic table.
    /// Empty or singleton slices have no joint test.
    pub fn joint(self: *Slice) !?Test {
        const m = &self.view;
        const a = m.inf.fit.a;
        var rows: std.ArrayList(f64) = .empty;
        defer rows.deinit(a);
        var count: usize = 0;
        for (self.levels, 0..) |right, j| {
            for (self.levels[0..j]) |left| {
                m.differenceCoefficients(left, right, m.work) catch |err| switch (err) {
                    error.NonEstimable => continue,
                    else => return err,
                };
                _ = m.inf.contrast(m.work) catch |err| switch (err) {
                    error.NonEstimable => continue,
                    else => return err,
                };
                try rows.appendSlice(a, m.work);
                count += 1;
                break;
            }
        }
        if (count == 0) return null;
        const nulls = try a.alloc(f64, count);
        defer a.free(nulls);
        @memset(nulls, 0);
        return m.inf.joint(rows.items, nulls) catch |err| switch (err) {
            error.EmptyHypothesis => null,
            else => return err,
        };
    }

    /// A family borrows this slice. Release it before deinit().
    pub fn comparisons(self: *Slice, options: adjust.Options) !adjust.Family {
        return adjust.Family.init(&self.view, self.levels, options);
    }
};
