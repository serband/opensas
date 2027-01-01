//! Reusable fits. Keep the training coding, including the observed
//! interaction cells, without retaining a reader or its source dataset.
const std = @import("std");
const stream = @import("stream.zig");
const design = stream.design;
const rows = @import("design_rows.zig");
const Column = @import("../dataset.zig").Column;
const Value = @import("../value.zig").Value;
const Budget = @import("../engine/budget.zig").Budget;
const ColSpec = @import("../engine/column_table.zig").ColSpec;
const Prediction = @import("model_inference.zig").Prediction;
const Allocator = std.mem.Allocator;

pub const Model = struct {
    fit: design.Fit,
    summary: ?@import("model_margins.zig").Summary = null,
    encoding: rows.Encoder,
    schema: []ColSpec,
    predictors: []?Column,
    storage: std.heap.ArenaAllocator,

    pub const Method = union(enum) { least_squares, glm: stream.glm.Options };

    /// Stream a native fitted model to an atomic file. Never overwrite by default.
    pub fn save(self: *Model, io: std.Io, dir: std.Io.Dir, path: []const u8, options: struct { replace: bool = false }) !void {
        return @import("model_store.zig").save(self, io, dir, path, options.replace);
    }

    /// Restore a scoring model without a training reader or dataset.
    pub fn restore(budget: *Budget, io: std.Io, dir: std.Io.Dir, path: []const u8) !Model {
        return @import("model_store.zig").restore(budget, io, dir, path);
    }

    /// The budget and I/O context must remain available. Self-contained
    /// VALUE definitions can outlive the original catalog.
    pub fn train(budget: *Budget, input: *stream.Reader, plan: design.Plan, method: Method) !Model {
        return trainFor(budget, input, plan, null, method);
    }

    pub fn trainFor(budget: *Budget, input: *stream.Reader, plan: design.Plan, cohort: ?*const design.Reader, method: Method) !Model {
        var reader = try design.Reader.openFor(budget, input, plan, cohort);
        errdefer reader.deinit();
        var fit = switch (method) {
            .least_squares => try design.leastSquaresWithOptions(&reader, .{ .covariance = true }),
            .glm => |opts| blk: {
                var options = opts;
                options.covariance = true;
                break :blk try stream.glm.fit(&reader, options);
            },
        };
        errdefer fit.deinit();
        return take(&reader, &fit);
    }

    /// Call after any training diagnostics. On success this consumes both
    /// the original design reader and its fit. On error both remain owned
    /// by the caller. All inference cursors must be closed before transfer.
    pub fn take(reader: *design.Reader, fit: *design.Fit) !Model {
        if (reader.projection != null) return error.SchemaMismatch;
        if (fit.factor == null) return error.CovarianceUnavailable;
        if (fit.design_id != reader.id or reader.width != fit.beta.len) return error.SchemaMismatch;
        var storage = std.heap.ArenaAllocator.init(fit.a);
        errdefer storage.deinit();
        const a = storage.allocator();
        var encoding = reader.encoder();
        const plan = reader.plan;
        const columns = reader.input.descriptor.columns.items;
        const predictors = try a.alloc(?Column, columns.len);
        @memset(predictors, null);
        const terms = try a.dupe(design.Interaction, plan.interactions);
        encoding.plan.numeric = try a.dupe(usize, plan.numeric);
        encoding.plan.classes = try a.dupe(design.Effect, plan.classes);
        encoding.plan.interactions = terms;
        mark(predictors, columns, plan.numeric, plan.classes);
        if (plan.offset) |o| predictors[o.column()] = columns[o.column()];
        for (terms) |*term| {
            term.numeric = try a.dupe(usize, term.numeric);
            term.classes = try a.dupe(design.Effect, term.classes);
            mark(predictors, columns, term.numeric, term.classes);
        }
        for (predictors) |*slot| {
            if (slot.*) |col| slot.* = .{ .name = try a.dupe(u8, col.name), .type = col.type };
        }

        const summary = try @import("model_margins.zig").Summary.capture(a, reader);

        // All fallible work precedes the transfer. Index.schema borrows
        // reader.schema. Move those buffers together without a second spool.
        for (plan.classes) |c| c.store.retain();
        for (terms) |term| for (term.classes) |c| c.store.retain();
        const model = Model{
            .fit = fit.*,
            .summary = summary,
            .encoding = encoding,
            .schema = reader.schema,
            .predictors = predictors,
            .storage = storage,
        };
        fit.a.free(reader.x);
        fit.* = undefined;
        reader.* = undefined;
        return model;
    }

    fn mark(dst: []?Column, src: []const Column, numeric: []const usize, classes: []const design.Effect) void {
        for (numeric) |slot| dst[slot] = src[slot];
        for (classes) |c| {
            const slot = c.store.options.column;
            dst[slot] = src[slot];
        }
    }

    pub fn deinit(self: *Model) void {
        const a = self.fit.a;
        const e = self.encoding;
        for (e.blocks) |*block| if (block.cells) |*index| index.deinit();
        for (e.plan.interactions) |term| for (term.classes) |c| c.store.deinit();
        for (e.plan.classes) |c| c.store.deinit();
        a.free(e.blocks);
        a.free(e.entries);
        a.free(e.key);
        a.free(self.schema);
        self.storage.deinit();
        self.fit.deinit();
        self.* = undefined;
    }

    /// Resolve by SAS name and type before reading a single row. Only
    /// predictors need to exist in the new projection. Cursors borrow the
    /// model and input and may be used sequentially on the same thread.
    pub fn bind(self: *Model, input: *stream.Reader, alpha: f64) !Scorer {
        const a = self.fit.a;
        const map = try a.alloc(?usize, self.predictors.len);
        errdefer a.free(map);
        @memset(map, null);
        for (self.predictors, map) |predictor, *slot| {
            const wanted = predictor orelse continue;
            for (input.descriptor.columns.items, 0..) |col, i| {
                if (!std.ascii.eqlIgnoreCase(wanted.name, col.name)) continue;
                if (slot.* != null or col.type != wanted.type) return error.SchemaMismatch;
                slot.* = i;
            }
            if (slot.* == null) return error.MissingPredictor;
        }
        const cells = try a.alloc(Value, map.len);
        errdefer a.free(cells);
        const inference = try self.fit.inference(alpha);
        input.rewind();
        return .{ .input = input, .encoding = self.encoding, .map = map, .cells = cells, .inference = inference };
    }
};

pub const Scorer = struct {
    input: *stream.Reader,
    encoding: rows.Encoder,
    map: []?usize,
    cells: []Value,
    inference: design.Inference,

    pub const Score = struct { source_number: usize, prediction: ?Prediction };

    pub fn deinit(self: *Scorer) void {
        const a = self.inference.fit.a;
        a.free(self.map);
        a.free(self.cells);
        self.inference.deinit();
        self.* = undefined;
    }

    pub fn next(self: *Scorer) !?Score {
        const obs = try self.input.next() orelse return null;
        for (self.cells, self.map) |*cell, source| {
            cell.* = if (source) |i| obs.cells[i] else Value.missing;
        }
        const row = try self.encoding.score(stream.selection.Observation.init(self.cells, obs.source_number, .{}));
        var score = Score{ .source_number = row.source_number, .prediction = null };
        const entries = row.entries orelse return score;
        score.prediction = self.inference.predictSparseOffset(entries, row.offset) catch |err| switch (err) {
            error.NonEstimable => null,
            else => return err,
        };
        return score;
    }
};
