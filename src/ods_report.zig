//! Replay reduced Summary rows, never the input, for SAS listing panels.
//! One BY header, one level and the panel geometry survive at a time.
const std = @import("std");
const sas = @import("sas");
const work = sas.engine.work;
const listing = sas.means_listing;
const summary = sas.proc.ods_summary;
const Allocator = std.mem.Allocator;

pub const Output = struct {
    staged: ?*sas.engine.delivery.Channel,
    a: Allocator,
    out: *std.ArrayList(u8),

    fn submit(self: Output, bytes: []const u8) !void {
        if (self.staged) |dest| {
            dest.write(bytes);
            if (dest.failure) |failure| return failure;
        } else try self.out.appendSlice(self.a, bytes);
    }
};

fn prefixBytes(ds: *const sas.dataset.Dataset, n: usize) usize {
    var width: usize = 0;
    for (ds.columns.items[0..n]) |c| width += if (c.type == .num) 8 else c.len.?;
    return width;
}

fn common(ds: *const sas.dataset.Dataset, o: summary.Options, by_width: usize, l: []const u8, r: []const u8) usize {
    var off = by_width;
    for (ds.columns.items[o.by.len..][0..o.class.len], 0..) |c, i| {
        const w = if (c.type == .num) 8 else c.len.?;
        if (!std.mem.eql(u8, l[off..][0..w], r[off..][0..w])) return i;
        off += w;
    }
    return o.class.len;
}

pub fn render(a: Allocator, output: Output, cx: sas.proc.ProcCtx, ds: *sas.dataset.Dataset, o: summary.Options, t: *summary.Table, spool: *work.Spool, is_summary: bool) !void {
    const raw = try a.alloc(u8, spool.width);
    defer a.free(raw);
    const by_width = prefixBytes(&t.ds, o.by.len);
    const prev = try a.alloc(u8, prefixBytes(&t.ds, o.by.len + o.class.len));
    defer a.free(prev);
    const rep = try a.alloc(sas.Value, ds.columns.items.len);
    defer a.free(rep);
    var page = std.heap.ArenaAllocator.init(a);
    defer page.deinit();
    var level = std.heap.ArenaAllocator.init(a);
    defer level.deinit();
    var rows = work.SpoolRows{ .spool = spool };
    const lay = sas.listing_center.Layout.current();
    var ordinal: usize = 0;
    var printed = false;
    while (rows.cursor < spool.rows) {
        _ = page.reset(.retain_capacity);
        const pa = page.allocator();
        const first = rows.cursor;
        if (!try rows.nextRawInto(raw)) return error.IncompleteRead;
        @memcpy(prev, raw[0..prev.len]);
        ordinal += 1;
        const path = if (o.by.len > 0) try std.fmt.allocPrint(pa, "{s}.ByGroup{d}.Summary", .{ if (is_summary) "Summary" else "Means", ordinal }) else if (is_summary) "Summary.Summary" else "Means.Summary";
        const visible = cx.listing.?.accepts(path);
        work.unpack(&t.ds, raw, t.cells);
        for (o.by, 0..) |ci, i| rep[ci] = t.cells[i];
        var text: std.ArrayList(u8) = .empty;
        if (visible) {
            if (!printed) try sas.proc.meansTitle(pa, &text, lay, cx.page_titles);
            if (printed) try text.append(pa, '\n');
            if (o.by.len > 0 and !sas.io.global_nobyline) {
                if (printed) try text.append(pa, '\n');
                try sas.proc.meansByLine(pa, &text, lay, ds, rep, o.by);
                if (!printed) try text.append(pa, '\n');
            }
            if (!printed) try lay.line(pa, &text, if (is_summary) "The SUMMARY Procedure" else "The MEANS Procedure");
            printed = true;
        }
        var shape: listing.Table = undefined;
        var keys: []listing.Col = &.{};
        var stats: []listing.Col = &.{};
        if (visible) {
            shape = try sas.proc.summaryLevel(pa, cx.diags, ds, o, t, rep);
            keys = try pa.dupe(listing.Col, shape.keys);
            stats = try pa.dupe(listing.Col, shape.stats);
            shape.keys = keys;
            shape.stats = stats;
        }
        // Measure the actual widths, including long numeric keys. Detect
        // contiguous BY boundaries without holding an index of all groups.
        var end = rows.cursor;
        while (try rows.nextRawInto(raw)) {
            if (!std.mem.eql(u8, prev[0..by_width], raw[0..by_width])) break;
            end = rows.cursor;
            if (!visible) continue;
            _ = level.reset(.retain_capacity);
            work.unpack(&t.ds, raw, t.cells);
            const one = try sas.proc.summaryLevel(level.allocator(), cx.diags, ds, o, t, rep);
            for (keys, one.keys) |*dst, src| dst.width = @max(dst.width, src.width);
            for (stats, one.stats) |*dst, src| dst.width = @max(dst.width, src.width);
        }
        if (!visible) {
            try rows.seek(end);
            continue;
        }
        for (o.class, 0..) |ci, i| if (keys[i].width > 12 and ds.columns.items[ci].type == .num) {
            const c = ds.columns.items[ci];
            keys[i].head = (try listing.wrapHead(pa, sas.proc.meansLabel(c) orelse c.name, keys[i].width)).head;
        };
        for (try listing.panels(pa, lay, shape)) |panel| {
            try panel.header(pa, &text, lay, shape);
            try output.submit(text.items);
            text.clearRetainingCapacity();
            try rows.seek(first);
            while (rows.cursor < end) {
                const later = rows.cursor != first;
                if (!try rows.nextRawInto(raw)) return error.IncompleteRead;
                const repeated = if (later) common(&t.ds, o, by_width, prev, raw) else 0;
                @memcpy(prev, raw[0..prev.len]);
                _ = level.reset(.retain_capacity);
                const la = level.allocator();
                work.unpack(&t.ds, raw, t.cells);
                const one = try sas.proc.summaryLevel(la, cx.diags, ds, o, t, rep);
                var line: std.ArrayList(u8) = .empty;
                try panel.body(la, &line, shape, one, repeated, later);
                try output.submit(line.items);
            }
            try panel.footer(pa, &text);
            try output.submit(text.items);
            text.clearRetainingCapacity();
        }
    }
    if (printed) if (cx.page_titles) |titles| {
        _ = page.reset(.retain_capacity);
        var foot: std.ArrayList(u8) = .empty;
        try titles.emitFootnotes(page.allocator(), &foot);
        try output.submit(foot.items);
    };
}
