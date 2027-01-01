//! Per-CLASS summaries and ordered value counts share the engine's hash
//! and external reduction. A group or tie run never owns its observations.
const std = @import("std");
const stream = @import("stream.zig");
const Store = stream.ClassStore;
const engine = @import("../engine/aggregate.zig");
const ct = @import("../engine/column_table.zig");
const Value = @import("../value.zig").Value;

pub const Counts = struct {
    pub const fields = 2;
    n: f64 = 0,
    sumw: f64 = 0,

    pub fn updatePacked(self: *Counts, bytes: []const u8) !void {
        try self.update(ct.readF64(bytes), ct.readF64(bytes[8..]));
    }

    fn update(self: *Counts, f: f64, weight: f64) !void {
        self.n += f;
        self.sumw += f * weight;
        if (!std.math.isFinite(self.n) or !std.math.isFinite(self.sumw)) return error.Overflow;
    }
};

pub const Moments = struct {
    pub const fields = 3;
    valid: Counts = .{},
    nmiss: f64 = 0,
    mean: f64 = Value.missing.num,
    css: f64 = Value.missing.num,
    min: f64 = Value.missing.num,
    max: f64 = Value.missing.num,
    anchor: f64 = 0,
    shift: f64 = 0,

    pub fn updatePacked(self: *Moments, bytes: []const u8) !void {
        try self.update(ct.readF64(bytes), ct.readF64(bytes[8..]), ct.readF64(bytes[16..]));
    }

    pub fn update(self: *Moments, x: f64, f: f64, weight: f64) !void {
        if (std.math.isNan(x)) {
            self.nmiss += f;
            if (!std.math.isFinite(self.nmiss)) return error.Overflow;
            return;
        }
        if (self.valid.n == 0) {
            self.min = x;
            self.max = x;
        }
        self.min = @min(self.min, x);
        self.max = @max(self.max, x);
        const previous = self.valid.sumw;
        try self.valid.update(f, weight);
        const w = f * weight;
        if (w == 0) return;
        if (previous == 0) {
            self.anchor = x;
            self.mean = x;
            self.css = 0;
            return;
        }
        // Center before updating the mean to retain small differences
        // between large observations. A frequency is one weighted update.
        const delta = (x - self.anchor) - self.shift;
        self.shift += delta * (w / self.valid.sumw);
        self.mean = self.anchor + self.shift;
        self.css += delta * (w * (previous / self.valid.sumw)) * delta;
        if (!std.math.isFinite(self.mean) or !std.math.isFinite(self.css)) return error.Overflow;
    }
};

const Input = struct {
    reader: *stream.Reader,
    store: *Store,
    column: usize,
    distribution: bool,

    pub fn rewind(self: *Input) void {
        self.reader.rewind();
    }

    pub fn finishIfExhausted(self: *Input) !bool {
        return self.reader.rows.finishIfExhausted();
    }

    pub fn nextRawInto(self: *Input, raw: []u8) !bool {
        const o = self.store.options;
        while (try self.reader.nextSelected(o.policy)) |obs| {
            const x = obs.cells[self.column].num;
            if (self.distribution and std.math.isNan(x)) continue;
            const f = obs.frequency.num;
            const w = obs.weight.num;
            if (f == 0) continue;
            if (!std.math.isFinite(f) or f < 0 or !std.math.isFinite(w) or w < 0 or std.math.isInf(x)) return error.InvalidObservation;
            const rank = try self.store.lookup(obs.cells[o.column]) orelse {
                if (o.membership.missing == .exclude and obs.isMissing(o.column)) continue;
                return error.MissingLevel;
            };
            ct.writeF64(raw, @floatFromInt(rank));
            ct.writeF64(raw[8..], x);
            ct.writeF64(raw[16..], f);
            ct.writeF64(raw[24..], w);
            return true;
        }
        return false;
    }
};

/// emit(rank, Moments) for each nonempty class, including all-missing groups.
pub fn summarize(reader: *stream.Reader, store: *Store, column: usize, sink: anytype) !engine.Metrics {
    return run(Moments, reader, store, column, sink);
}

/// emit(rank, value, Counts) in rank then ascending numeric order. Missing
/// measurements are excluded. Cumulative counts can be consumed online.
pub fn distribution(reader: *stream.Reader, store: *Store, column: usize, sink: anytype) !engine.Metrics {
    return run(Counts, reader, store, column, sink);
}

fn run(comptime State: type, reader: *stream.Reader, store: *Store, column: usize, sink: anytype) !engine.Metrics {
    if (column >= reader.cells.len or store.options.column >= reader.cells.len or reader.descriptor.columns.items[column].type != .num) return error.SchemaMismatch;
    const Output = struct {
        target: @TypeOf(sink),
        pub fn emit(self: *@This(), key: []const u8, state: []const State) !void {
            const rank: usize = @intFromFloat(ct.readF64(key));
            if (State == Counts) return self.target.emit(rank, ct.readF64(key[8..]), state[0]);
            return self.target.emit(rank, state[0]);
        }
    };
    const num = ct.ColSpec.num;
    const schema = [_]ct.ColSpec{ num("rank"), num("value"), num("frequency"), num("weight") };
    const keys = [_]@import("../engine/external_sort.zig").SortKey{ .{ .col = 0 }, .{ .col = 1 } };
    var rows = Input{ .reader = reader, .store = store, .column = column, .distribution = State == Counts };
    rows.rewind();
    defer rows.rewind();
    var output = Output{ .target = sink };
    return engine.reduceWith(State, store.budget, store.io, &schema, keys[0 .. schema.len - State.fields], reader.rows.scan.source.count(), &rows, &output);
}
