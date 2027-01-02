//! sas7bdat (`.sas7bdat`) reader/writer — the native SAS dataset format. Undocumented
//! by SAS, but reverse-engineered by the sas7bdat R package (Shotwell) and
//! readstat/pyreadstat, which this ports. Layout:
//!
//! Portions ported from ReadStat (https://github.com/WizardMac/ReadStat),
//! MIT License, Copyright (c) 2013-2016 Evan Miller.
//!
//!   header (header_length bytes) — magic, endianness/word-size flags, then
//!     header_length / page_size / page_count.
//!   pages (page_count × page_size) — each a 16-byte page header (page type,
//!     block count, subheader-pointer count) followed by, in a META/MIX page, a
//!     downward-growing array of subheader pointers whose targets carry the
//!     schema, and, in a MIX/DATA page, fixed-width observation rows.
//!
//! Schema comes from standard subheaders keyed by a 4-byte signature: ROW_SIZE
//! (row length + total row count), COL_SIZE (column count), COLUMN_TEXT (a
//! string pool), COLUMN_NAME ((pool, offset, len) per column) and COLUMN_ATTRS
//! (in-row offset, width, type per column — numerics are packed first, so the
//! per-column offset is authoritative, not declaration order); COLUMN_FORMAT
//! carries labels, formats, and informats (with width/digits) and ROW_SIZE
//! carries the dataset label and TYPE=; the writer emits the standard 64-bit
//! layout with these subheaders. A char value is
//! blank/nul-padded bytes; a numeric is a little-endian IEEE double, optionally
//! truncated to `width < 8` high-order bytes; a SAS missing is a NaN.
//!
//! Scope (ponytail: what real CDISC/SDTM files need — verified byte-exact against
//! pyreadstat on real SDTM files): little-endian, uncompressed. Both bitnesses:
//!   - 32-bit (byte-32 == 0x22) and 64-bit/u64 (0x33) are both read. The u64 path
//!     widens page offsets, subheader-pointer entries and per-subheader field
//!     offsets (ported from readstat); verified byte-exact vs pyreadstat on a real
//!     64-bit file (testdata/test7.sas7bdat, all 10×100 cells). Every width-varying
//!     read routes through `rdw()` — one branch, not scattered inline `if`s — which
//!     both reads cleaner AND (load-bearing) keeps register pressure in `read()`
//!     low enough that the Zig 0.16 self-hosted x86_64 backend allocates it
//!     correctly; the scattered-ternary version miscompiled `a1` on that backend
//!     (green under -fllvm and on aarch64, red on self-hosted x86_64 — the CI arch).
//!   - RLE/RDC compression → not handled (the corpus is all uncompressed); a
//!     compressed row would decode as garbage. Upgrade: SASYZCRL/SASYZCR2.
//!   - metadata: the writer embeds the dataset label, column labels, and
//!     format/informat names with width/digits in the standard 64-bit layout;
//!     the reader reads all of them back. Plain directory outputs still write the
//!     `.labels` sidecar for existing library workflows; encrypted outputs
//!     suppress it (and the CSV) and rely on the in-file metadata.
//!   - encryption: `sas7bdat_crypto.zig` handles AES and AES2 page encryption.
//!     The reader checks the decrypted page structure before returning rows.
//!   - the writer is 64-bit/a1=4 only; it emits a MIX metadata page plus DATA
//!     pages, the standard subheaders, and an optional encryption envelope. The
//!     reader also accepts the historic 32-bit layout.

const std = @import("std");
const Dataset = @import("dataset.zig").Dataset;
const SortedKey = @import("dataset.zig").SortedKey;
const NameRef = struct { text: usize, off: usize, len: usize, sort: u8 };
const Value = @import("value.zig").Value;
const Crypto = @import("sas7bdat_crypto.zig");

pub const Error = error{
    NotSas7bdat,
    Unsupported,
    OutOfMemory,
    Damaged,
    KeyRequired,
    WrongKey,
    UnsupportedEncryption,
    PasswordRequired,
};

pub const Credential = Crypto.Credential;
pub const Encryption = Crypto.Encryption;

pub const OpenOptions = struct {
    credential: ?*const Credential = null,
};

pub const WriteOptions = struct {
    encryption: Encryption = .none,
    credential: ?*const Credential = null,
    /// Optional lower bound on the page size. The streaming writer uses this
    /// to guarantee a data row fits even when the metadata prefix is generated
    /// from an empty schema-only Dataset.
    min_page_size: ?usize = null,
};

const magic = [_]u8{
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0xc2, 0xea, 0x81, 0x60, 0xb3, 0x14, 0x11, 0xcf, 0xbd, 0x92, 0x08, 0x00,
    0x09, 0xc7, 0x31, 0x8c, 0x18, 0x1f, 0x10, 0x11,
};

// 32-bit page-layout constants; the u64 (0x33) file widens these (see read()).
const page_header_len = 16; // page-type is at page_start + this
const sp_len = 12; // one subheader pointer

// Subheader signatures (4-byte LE ints).
const sig_row_size = 0xF7F7F7F7;
const sig_col_size = 0xF6F6F6F6;
const sig_col_text = 0xFFFFFFFD;
const sig_col_name = 0xFFFFFFFF;
const sig_col_attr = 0xFFFFFFFC;
const sig_col_format = 0xFFFFFBFE; // Column Format/Label subheader (one per column)

// Page types (low byte-pair, page_start+16).
const page_data = 0x0100;
const page_mix = 0x0200;

const Col = struct { off: usize, width: usize, is_char: bool, name: []const u8, format: []const u8 = "", informat: []const u8 = "", label: []const u8 = "" };

const Metadata = struct {
    ds: *Dataset,
    cols: []Col,
    row_len: usize,
    row_count: usize,
};

/// Parse an already-decrypted `.sas7bdat` image into a Dataset named `name`.
/// When `copy_strings` is true, every string stored in the Dataset is copied
/// out of `bytes`, allowing the caller to wipe the image afterwards.
fn parseMetadata(a: std.mem.Allocator, bytes: []const u8, name: []const u8, lay: Layout, copy_strings: bool) Error!Metadata {
    // Header alignment (byte 35) is independent of pointer width (byte 32).
    // Reuse the validated layout: Zig 0.16's x86_64 backend lost the four-byte
    // shift when this function recomputed it for aligned 32-bit files (GH#109).
    const u64f = lay.u64f;
    const w = lay.w;
    const phl = lay.phl;
    const spl = lay.spl;
    const rs_len_off: usize = if (u64f) 40 else 20; // ROW_SIZE row_length
    const rs_cnt_off: usize = if (u64f) 48 else 24; // ROW_SIZE total_row_count
    // STAT-DATASET-001: ROW_SIZE carries the data set TYPE= as a text-pool ref
    // (index, offset, length u16s) — u64 +684, 32-bit +356 (readstat's 328-byte
    // u64 delta). Located by diffing SAS 9.4 files written with no TYPE=, CORR,
    // COV and a user type (MIX-only and MIX+DATA layouts); the ref points at
    // pool +20 (8 bytes, blank = ordinary set). The 32-bit offset is confirmed by
    // the real hadley/tagged_na files (blank type, DATASTEP creator ref at +374).
    const type_ref: usize = if (u64f) 684 else 356;
    // LABEL occupies the six-byte text reference immediately before TYPE=.
    const label_ref: usize = if (u64f) 678 else 350;
    const fmt_ref: usize = if (u64f) 46 else 34; // COL_FORMAT FORMAT text-ref (idx/off/len u16s); the LABEL ref is the triple at fmt_ref+6
    // COL_ATTR: entries start at soff+w+8, one entry is w+8 wide, its width field is
    // at e+w (a u32) and its type byte at e+w+6 (all derived from w, no extra locals).

    // Pass 1: walk every non-DATA page's subheaders to build the schema. The
    // string pool (COLUMN_TEXT) may span subheaders, so index those first.
    var row_len: usize = 0;
    var row_count: usize = 0;
    var rs_soff: usize = 0;
    var rs_slen: usize = 0;
    var texts = std.ArrayList(usize).empty; // pool base = subheader start + w
    defer texts.deinit(a);
    var attrs = std.ArrayList(struct { off: usize, width: usize, is_char: bool }).empty;
    defer attrs.deinit(a);
    var names = std.ArrayList(NameRef).empty;
    defer names.deinit(a);
    // COLUMN_FORMAT, one per column: INFORMAT + FORMAT + LABEL text-pool
    // triples, plus their width/decimal fields. Preserve width/digits: an
    // encrypted member has no .labels sidecar to restore them afterwards.
    var formats = std.ArrayList(struct {
        text: usize,
        off: usize,
        len: usize,
        itext: usize,
        ioff: usize,
        ilen: usize,
        ltext: usize,
        loff: usize,
        llen: usize,
        fmt_w: usize,
        fmt_d: usize,
        inf_w: usize,
        inf_d: usize,
    }).empty;
    defer formats.deinit(a);

    // First sweep: locate COLUMN_TEXT pools (referenced by name offsets). The pool
    // blob begins at soff + w (readstat's subheader+signature_size).
    for (0..lay.page_count) |pg| {
        const base = lay.header_len + pg * lay.page_size;
        if (base + phl + 8 > bytes.len) break;
        if (rd16(bytes, base + phl) == page_data) continue;
        const nsub = rd16(bytes, base + phl + 4);
        for (0..nsub) |i| {
            const p = base + phl + 8 + i * spl;
            if (p + spl > bytes.len) break;
            const soff = base + rdw(bytes, p, u64f);
            const slen = rdw(bytes, p + w, u64f);
            if (slen < w or soff + slen > bytes.len) continue;
            if (rd32(bytes, soff) == sig_col_text) try texts.append(a, soff + w);
        }
    }

    // Second sweep: the sizing + name + attribute subheaders. Field offsets widen
    // in the u64 layout; see the deltas above.
    for (0..lay.page_count) |pg| {
        const base = lay.header_len + pg * lay.page_size;
        if (base + phl + 8 > bytes.len) break;
        if (rd16(bytes, base + phl) == page_data) continue;
        const nsub = rd16(bytes, base + phl + 4);
        for (0..nsub) |i| {
            const p = base + phl + 8 + i * spl;
            if (p + spl > bytes.len) break;
            const soff = base + rdw(bytes, p, u64f);
            const slen = rdw(bytes, p + w, u64f);
            if (slen < w or soff + slen > bytes.len) continue;
            switch (rd32(bytes, soff)) {
                sig_row_size => {
                    row_len = rdw(bytes, soff + rs_len_off, u64f);
                    row_count = rdw(bytes, soff + rs_cnt_off, u64f);
                    rs_soff = soff;
                    rs_slen = slen;
                },
                sig_col_attr => {
                    // (w+8)-byte header, then (w+8)-byte entries; width @ e+w (u32),
                    // type byte @ e+w+6. (32-bit: 12/12, +4, +10 — as always.)
                    var e = soff + w + 8;
                    while (e + w + 8 <= soff + slen) : (e += w + 8) {
                        try attrs.append(a, .{
                            .off = rdw(bytes, e, u64f),
                            .width = rd32(bytes, e + w),
                            .is_char = bytes[e + w + 6] == 2,
                        });
                    }
                },
                sig_col_name => {
                    // (w+8)-byte header, then 8-byte (text_idx, off, len, sort, reserved) entries.
                    var e = soff + w + 8;
                    while (e + 8 <= soff + slen) : (e += 8) {
                        const ln = rd16(bytes, e + 4);
                        if (ln == 0) continue;
                        try names.append(a, .{ .text = rd16(bytes, e), .off = rd16(bytes, e + 2), .len = ln, .sort = bytes[e + 6] });
                    }
                },
                sig_col_format => {
                    // One subheader per column, in column order (readstat's
                    // sas7bdat_parse_column_format_subheader). The FORMAT text-pool
                    // ref is (index, offset, length) u16s at soff + fmt_ref: +34
                    // (32-bit) or +46 (u64); the LABEL ref is the next triple,
                    // fmt_ref+6/+8/+10. Both verified byte-exact vs real SAS files
                    // (hadley.sas7bdat 32-bit, which carries both a format and a
                    // label triple; test7.sas7bdat u64) — the old
                    // +22/+24/+26 triple was a guess that only matched a hand-built
                    // buffer. A subheader too short to hold BOTH refs is an
                    // unrecognised shape: Damaged, never a silently-dropped label
                    // (GAP-sas7bdatlabelsubheader; real files are 52/64 bytes).
                    if (slen < fmt_ref + 12) return error.Damaged;
                    try formats.append(a, .{
                        .text = rd16(bytes, soff + fmt_ref),
                        .off = rd16(bytes, soff + fmt_ref + 2),
                        .len = rd16(bytes, soff + fmt_ref + 4),
                        .itext = rd16(bytes, soff + fmt_ref - 6),
                        .ioff = rd16(bytes, soff + fmt_ref - 4),
                        .ilen = rd16(bytes, soff + fmt_ref - 2),
                        .ltext = rd16(bytes, soff + fmt_ref + 6),
                        .loff = rd16(bytes, soff + fmt_ref + 8),
                        .llen = rd16(bytes, soff + fmt_ref + 10),
                        .fmt_w = rd16(bytes, soff + 24),
                        .fmt_d = rd16(bytes, soff + 26),
                        .inf_w = rd16(bytes, soff + 28),
                        .inf_d = rd16(bytes, soff + 30),
                    });
                },
                else => {},
            }
        }
    }

    // Attributes carry the true column count and per-column layout; names align
    // to them by order (COL_SIZE agrees but is redundant).
    const ncol = attrs.items.len;
    if (ncol == 0) return error.NotSas7bdat;
    const cols = try a.alloc(Col, ncol);
    for (cols, 0..) |*c, i| {
        const at = attrs.items[i];
        var nm: []const u8 = "";
        if (i < names.items.len) {
            const n = names.items[i];
            if (n.text < texts.items.len) {
                const s = texts.items[n.text] + n.off;
                if (s + n.len <= bytes.len) nm = std.mem.trimEnd(u8, bytes[s .. s + n.len], " \x00");
            }
        }
        var fmt: []const u8 = "";
        var inf: []const u8 = "";
        var lbl: []const u8 = "";
        if (i < formats.items.len) {
            const f = formats.items[i];
            var fmt_raw: []const u8 = "";
            if (f.len > 0 and f.text < texts.items.len) {
                const s = texts.items[f.text] + f.off;
                if (s + f.len <= bytes.len) fmt_raw = std.mem.trimEnd(u8, bytes[s .. s + f.len], " \x00");
            }
            var inf_raw: []const u8 = "";
            if (f.ilen > 0 and f.itext < texts.items.len) {
                const s = texts.items[f.itext] + f.ioff;
                if (s + f.ilen <= bytes.len) inf_raw = std.mem.trimEnd(u8, bytes[s .. s + f.ilen], " \x00");
            }
            if (f.llen > 0 and f.ltext < texts.items.len) {
                const s = texts.items[f.ltext] + f.loff;
                if (s + f.llen <= bytes.len) lbl = std.mem.trimEnd(u8, bytes[s .. s + f.llen], " \x00");
            }
            fmt = try fullFormatName(a, fmt_raw, f.fmt_w, f.fmt_d);
            inf = try fullFormatName(a, inf_raw, f.inf_w, f.inf_d);
        }
        // An encrypted read parses a temporary plaintext image; own every string
        // that the Dataset can retain so that image can be wiped afterwards.
        if (copy_strings) {
            nm = try a.dupe(u8, nm);
            lbl = try a.dupe(u8, lbl);
        }
        c.* = .{ .off = at.off, .width = at.width, .is_char = at.is_char, .name = nm, .format = fmt, .informat = inf, .label = lbl };
    }

    const ds = try a.create(Dataset);
    ds.* = Dataset.init(a, name);
    for (cols) |c| {
        _ = try ds.addColumn(c.name, if (c.is_char) .char else .num);
        if (c.format.len > 0) ds.setFormat(c.name, c.format);
        if (c.informat.len > 0) ds.setInformat(c.name, c.informat);
        // GAP-sas7bdatlabelsubheader PRECEDENCE (deliberate, not load order):
        // the in-file label is the BASE layer — what the file shipped with. A
        // sibling .labels sidecar (applied by the loader AFTER this read,
        // main.zig loadLibInputs) WINS on conflict: the sidecar records the
        // latest program state (LABEL statement / MODIFY). Pinned where the two
        // disagree by corpus sas7bdat_label_precedence.
        if (c.label.len > 0) ds.setLabel(c.name, c.label);
        // Restore declared storage widths even for empty tables. A null
        // numeric length denotes the default eight bytes throughout Dataset.
        const short_numeric = !c.is_char and c.width >= 3 and c.width < 8;
        if ((c.is_char and c.width > 0) or short_numeric) ds.setLen(c.name, c.width);
    }
    // BUG-sas7bdattruncread: columns parsed but no ROW_SIZE subheader = the
    // schema pages themselves were truncated mid-sweep — damaged, NOT a valid
    // empty dataset (a real 0-obs dataset still declares row_length > 0).
    if (row_len == 0) return error.Damaged;
    ds.encoding = bytes[70];
    if (u64f) try readSort(ds, bytes[rs_soff..][0..rs_slen], names.items);
    ds.ds_type = try readType(a, bytes, rs_soff, rs_slen, type_ref, texts.items, u64f);
    ds.label = try readDatasetLabel(a, bytes, rs_soff, rs_slen, label_ref, texts.items, u64f);
    return .{ .ds = ds, .cols = cols, .row_len = row_len, .row_count = row_count };
}

/// SAS 9.4 M9 x64 stores one-based ranks in COLUMN_NAME, with the high
/// bit for DESCENDING. Only publish a complete permutation. The independent
/// ROW_SIZE key count prevents stale flags from implying a new sort.
fn readSort(ds: *Dataset, row: []const u8, names: []const NameRef) !void {
    if (row.len < 762 or names.len != ds.columns.items.len) return;
    const count = rd16(row, 760);
    if (count == 0 or count > Dataset.max_sort_rank or count > names.len) return;
    var indices: [Dataset.max_sort_rank]?usize = @splat(null);
    var found: usize = 0;
    for (names, 0..) |ref, i| {
        if (ref.sort == 0) continue;
        const rank = ref.sort & 0x7f;
        if (rank == 0 or rank > count or indices[rank - 1] != null) return;
        indices[rank - 1] = i;
        found += 1;
    }
    if (found != count) return;
    const keys = try ds.arena.alloc(SortedKey, count);
    for (keys, 0..) |*key, j| {
        const i = indices[j].?;
        key.* = .{ .name = ds.columns.items[i].name, .desc = names[i].sort & 0x80 != 0 };
    }
    ds.recordSort(keys, row[758] & 0x80 != 0, row[758] & 0x40 != 0);
}

/// Parse an already-decrypted `.sas7bdat` image into a Dataset named `name`.
/// When `copy_strings` is true, every string stored in the Dataset is copied
/// out of `bytes`, allowing the caller to wipe the image afterwards.
fn parseDataset(a: std.mem.Allocator, bytes: []const u8, name: []const u8, lay: Layout, copy_strings: bool) Error!*Dataset {
    const md = try parseMetadata(a, bytes, name, lay, copy_strings);
    const ds = md.ds;
    const cols = md.cols;
    const row_len = md.row_len;
    const row_count = md.row_count;
    const ncol = cols.len;
    const phl = lay.phl;
    const spl = lay.spl;

    // Rows live in MIX (metadata + data) and DATA pages, in page order. A MIX
    // page's data begins after its subheader-pointer array (8-aligned); its row
    // count is block_count − subheader_count. A DATA page is all rows, starting
    // right after the page header. Stop at the declared total.
    var read_rows: usize = 0;
    for (0..lay.page_count) |pg| {
        if (read_rows >= row_count) break;
        const base = lay.header_len + pg * lay.page_size;
        if (base + phl + 4 > bytes.len) break;
        const ptype = rd16(bytes, base + phl);
        const block = rd16(bytes, base + phl + 2);
        var start: usize = undefined;
        var nrows: usize = undefined;
        if (ptype == page_mix) {
            const nsub = rd16(bytes, base + phl + 4);
            start = std.mem.alignForward(usize, phl + 8 + nsub * spl, 8);
            nrows = block - nsub;
        } else if (ptype == page_data) {
            start = phl + 8;
            nrows = block;
        } else continue;

        for (0..nrows) |r| {
            if (read_rows >= row_count) break;
            const ro = base + start + r * row_len;
            if (ro + row_len > bytes.len) break;
            const cells = try a.alloc(Value, ncol);
            for (cols, 0..) |c, i| {
                const field = bytes[ro + c.off .. ro + c.off + c.width];
                cells[i] = if (c.is_char) blk: {
                    const trimmed = std.mem.trimEnd(u8, field, " \x00");
                    // Plain files slice the (arena-owned, program-lived) file
                    // buffer directly instead of duping every cell — a 340MB
                    // source is millions of char cells, and the per-cell dupe
                    // dominated load time (BUG-clinhang). Encrypted files pass
                    // here with `copy_strings=true` because their temporary
                    // plaintext image is wiped when this function returns.
                    break :blk .{ .str = if (copy_strings) try a.dupe(u8, trimmed) else trimmed };
                } else readNumber(field);
            }
            try ds.rows.append(a, cells);
            read_rows += 1;
        }
    }
    // BUG-sas7bdattruncread: the declared row_count is authoritative. Walking off
    // EOF first means the file was truncated on disk — fail loud (the member then
    // fails to load and the step ERRORs) instead of returning a silently-partial
    // study, the clinical worst case. A complete file reads exactly row_count.
    if (read_rows < row_count) return error.Damaged;
    return ds;
}

const page_meta = 0x0000;
const aes_marker = "AES     ";
const aes2_marker = "AES2    ";

const Layout = struct {
    u64f: bool,
    a1: usize,
    w: usize,
    phl: usize,
    spl: usize,
    header_len: usize,
    page_size: usize,
    page_count: usize,
    timestamp_off: usize,
    extra_off: usize,
    marker_off: usize,
    page_mask_off: usize,
    check_off: usize,
};

fn parseLayout(bytes: []const u8) Error!Layout {
    if (bytes.len < 288 or !std.mem.eql(u8, bytes[0..32], &magic)) return error.NotSas7bdat;
    if (bytes[37] != 0x01) return error.Unsupported; // big-endian
    const u64f = bytes[32] == 0x33;
    const a1: usize = if (bytes[35] == 0x33) 4 else 0;
    const header_len = rd32(bytes, 196 + a1);
    const page_size = rd32(bytes, 200 + a1);
    const page_count = rdw(bytes, 204 + a1, u64f);
    if (header_len == 0 or page_size == 0) return error.NotSas7bdat;
    if (header_len > bytes.len) return error.Damaged;

    // header_end layout: release/host/version/os-vendor/os-name (72 bytes) then
    // the 48-byte extra area carrying the READ-password check, marker, page
    // number mask, and a timestamp copy for encrypted members.
    const timestamp_off = 164 + a1;
    var off: usize = timestamp_off;
    off += 16; // creation + modification doubles
    off += 16; // reserved
    off += 4; // header size
    off += 4; // page size
    off += if (u64f) 8 else 4; // page count
    off += 8; // reserved
    const extra_off = off + 72;
    return .{
        .u64f = u64f,
        .a1 = a1,
        .w = if (u64f) 8 else 4,
        .phl = if (u64f) 32 else 16,
        .spl = if (u64f) 24 else 12,
        .header_len = header_len,
        .page_size = page_size,
        .page_count = page_count,
        .timestamp_off = timestamp_off,
        .extra_off = extra_off,
        .marker_off = extra_off + 24,
        .page_mask_off = extra_off + 32,
        .check_off = extra_off,
    };
}

fn encryptionFromLayout(bytes: []const u8, lay: Layout) Error!Encryption {
    if (lay.extra_off + 48 > lay.header_len or lay.extra_off + 48 > bytes.len) return .none;
    const m = bytes[lay.marker_off..][0..8];
    var all_zero = true;
    for (m) |b| {
        if (b != 0) {
            all_zero = false;
            break;
        }
    }
    if (all_zero) return .none;
    if (std.mem.eql(u8, m, aes_marker)) return .aes;
    if (std.mem.eql(u8, m, aes2_marker)) return .aes2;
    return error.UnsupportedEncryption;
}

/// Classify a `.sas7bdat` image from its clear header. `.none` means the
/// ordinary plaintext path; a non-zero marker is never silently treated as
/// plaintext.
pub fn detectEncryption(bytes: []const u8) Error!Encryption {
    return encryptionFromLayout(bytes, try parseLayout(bytes));
}

/// True only for a SAS7BDAT image whose clear header advertises AES/AES2.
/// Malformed images return false; the normal read path reports their error.
pub fn isEncryptedSas7bdat(bytes: []const u8) bool {
    const kind = detectEncryption(bytes) catch return false;
    return kind != .none;
}

fn readF64(bytes: []const u8, off: usize) f64 {
    const bits = std.mem.readInt(u64, bytes[off..][0..8], .little);
    return @bitCast(bits);
}

/// SAS stores an encrypted member's no-READ-password marker in the header extra
/// area: the low 32 bits of the creation-time double followed by three copies
/// of that word XOR "LNoe". A different marker indicates READ-password
/// protection, which this reader does not implement.
fn checkNoReadPassword(bytes: []const u8, lay: Layout) Error!void {
    const ts = readF64(bytes, lay.timestamp_off);
    if (!std.math.isFinite(ts)) return error.Damaged;
    const bits: u64 = @bitCast(ts);
    const low: u32 = @truncate(bits);
    var low_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &low_bytes, low, .little);
    const noe = [4]u8{ 0x4c, 0x4e, 0x6f, 0x65 }; // "LNoe"
    var check: [4]u8 = undefined;
    for (0..4) |i| check[i] = low_bytes[i] ^ noe[i];
    if (!std.mem.eql(u8, bytes[lay.check_off..][0..4], &low_bytes)) return error.PasswordRequired;
    for (0..3) |i| {
        const off = lay.check_off + 4 + 4 * i;
        if (!std.mem.eql(u8, bytes[off..][0..4], &check)) return error.PasswordRequired;
    }
}

fn validDecryptedPage(page: []const u8, lay: Layout, pg: usize, page_mask: u32) bool {
    if (page.len < lay.page_size or lay.phl + 6 > lay.page_size) return false;
    const ptype = rd16(page, lay.phl);
    const block = rd16(page, lay.phl + 2);
    const nsub = rd16(page, lay.phl + 4);
    const known = ptype == page_meta or ptype == page_data or ptype == page_mix;
    if (!known) return false;
    if (lay.phl + 8 + nsub * lay.spl > lay.page_size) return false;
    if (ptype == page_data and nsub != 0) return false;
    if (ptype == page_mix and block < nsub) return false;

    // Page numbers are 1-based and XORed with the clear-header page mask. A
    // zero mask with zero stored numbers is tolerated the way SAS tolerates it
    // in plain/legacy headers; otherwise the value must match exactly.
    const stored = std.mem.readInt(u32, page[0..4], .little);
    if (page_mask != 0 or stored != 0) {
        if (pg >= std.math.maxInt(u32)) return false;
        const expected = page_mask ^ @as(u32, @intCast(pg + 1));
        if (stored != expected) return false;
    }
    return true;
}

pub fn read(a: std.mem.Allocator, bytes: []const u8, name: []const u8) Error!*Dataset {
    return readWithOptions(a, bytes, name, .{});
}

/// Key-aware read. Plaintext files use the existing zero-copy path; encrypted
/// files are decrypted into a temporary image, structurally verified, parsed
/// with owned strings, and then the temporary image/key material is wiped.
pub fn readWithOptions(a: std.mem.Allocator, bytes: []const u8, name: []const u8, opts: OpenOptions) Error!*Dataset {
    const lay = try parseLayout(bytes);
    const kind = try encryptionFromLayout(bytes, lay);
    if (kind == .none) return parseDataset(a, bytes, name, lay, false);

    if (lay.extra_off + 48 > lay.header_len or lay.extra_off + 48 > bytes.len) return error.Damaged;
    if (kind == .aes2 and (lay.header_len < 0x9c or bytes.len < 0x9c)) return error.Damaged;
    if (lay.page_size % 16 != 0) return error.Unsupported;
    if (lay.page_count == 0) return error.Damaged;
    if (lay.page_count > (bytes.len - lay.header_len) / lay.page_size) return error.Damaged;

    const cred = opts.credential orelse return error.KeyRequired;
    try checkNoReadPassword(bytes, lay);

    const creation_time = readF64(bytes, lay.timestamp_off);
    var field = [_]u8{0} ** 32;
    if (kind == .aes2) @memcpy(&field, bytes[0x7c..0x9c]);
    var pkey: Crypto.PageKey = undefined;
    Crypto.derivePageKey(kind, cred.slice(), creation_time, &field, &pkey) catch |e| return switch (e) {
        error.InvalidKey => error.KeyRequired,
        error.InvalidTimestamp, error.InvalidLength, error.DerivationFailed => error.Damaged,
    };
    defer Crypto.wipe(&pkey.key);

    const total = lay.header_len + lay.page_count * lay.page_size;
    const plain = try a.alloc(u8, total);
    defer {
        Crypto.wipe(plain);
        a.free(plain);
    }
    @memcpy(plain[0..lay.header_len], bytes[0..lay.header_len]);

    const page_mask = std.mem.readInt(u32, bytes[lay.page_mask_off..][0..4], .little);
    var pg: usize = 0;
    while (pg < lay.page_count) : (pg += 1) {
        const off = lay.header_len + pg * lay.page_size;
        const cin = bytes[off .. off + lay.page_size];
        const pout = plain[off .. off + lay.page_size];
        Crypto.aes256CbcDecrypt(pkey.key, pkey.iv, pout, cin) catch return error.Damaged;
        if (!validDecryptedPage(pout, lay, pg, page_mask)) return error.WrongKey;
    }

    return parseDataset(a, plain, name, lay, true) catch |e| switch (e) {
        error.Unsupported => error.Unsupported,
        error.OutOfMemory => error.OutOfMemory,
        else => error.WrongKey,
    };
}

// The 64-bit/a1=4 layout follows the public ReadStat writer. The MIX page
// holds metadata and the first rows. DATA pages hold the remaining rows.
const sig_col_list = 0xFFFFFFFE;
const w_min_page_size: usize = 8192;
const w_max_page_size: usize = 1 << 24;
// This writer emits a single column-attributes subheader with a 16-bit size.
pub const max_writer_columns = (std.math.maxInt(u16) - 28) / 16;
const w_phs: usize = 40;
const w_sps: usize = 24;
const w_pool_max: usize = 60000;

// Header bytes 0x20..0x53 from the 64-bit file layout include alignment,
// format, encoding and a repeated header block.
const header_mid = [_]u8{
    0x33, 0x22, 0x00, 0x33, 0x33, 0x01, 0x02, 0x31,
    0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x14,
    0x00, 0x00, 0x03, 0x01, 0x18, 0x1f, 0x10, 0x11,
    0x33, 0x22, 0x00, 0x33, 0x33, 0x01, 0x02, 0x31,
    0x01, 0x33, 0x01, 0x23, 0x33, 0x00, 0x14, 0x14,
    0x00, 0x20, 0x03, 0x01, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00,
};

const TextPool = struct { data: std.ArrayList(u8) = .empty };
const TextPos = struct { used: u16 = 0, len: u16 = 0 };
const TextRef = struct { index: u16 = 0, off: u16 = 0, len: u16 = 0 };

const PieceKind = enum { row_size, col_size, counts, col_text, col_name, col_attr, col_list, col_format };
const Piece = struct { kind: PieceKind, len: usize, index: usize };

const Location = struct { page: usize = 0, pos: usize = 0 };

const FormatSpec = struct { name: []const u8, is_char: bool, width: u16, digits: u16 };

const CountsInfo = struct {
    max_payload: usize,
    types_present: usize,
    positions: [7]Location,
};

const RowSizeInfo = struct {
    sort_count: usize,
    sort_flags: u8,
    row_len: usize,
    row_count: usize,
    page_size: usize,
    nsub_total: usize,
    formats_on_first_page: usize,
    hash_payload_size: usize,
    name_len_sum: usize,
    max_rows_on_mix: usize,
    rows_per_data_page: usize,
    page_count: usize,
    first_page_number: u32,
    first_format_position: usize,
    last_meta_position: usize,
    loc2_page: usize,
    loc2_block: usize,
    loc3_page: usize,
    loc3_block: usize,
    max_name_len: usize,
    max_label_len: usize,
    mix_padding: usize,
    label_ref: TextRef,
    dstype_ref: TextRef,
    blank_ref: TextRef,
    creator_ref: TextRef,
};

fn wr64(b: []u8, o: usize, v: u64) void {
    std.mem.writeInt(u64, b[o..][0..8], v, .little);
}
fn wrF64(b: []u8, o: usize, v: f64) void {
    std.mem.writeInt(u64, b[o..][0..8], @bitCast(v), .little);
}
fn writeSig(dst: []u8, sig: u32) void {
    if (sig >= 0xFF000000) {
        const signed: i32 = @bitCast(sig);
        const wide: i64 = signed;
        std.mem.writeInt(i64, dst[0..8], wide, .little);
    } else {
        std.mem.writeInt(u32, dst[0..4], sig, .little);
        @memset(dst[4..8], 0);
    }
}
fn writeTextRef(dst: []u8, ref: TextRef) void {
    std.mem.writeInt(u16, dst[0..2], ref.index, .little);
    std.mem.writeInt(u16, dst[2..4], ref.off, .little);
    std.mem.writeInt(u16, dst[4..6], ref.len, .little);
}
fn writeLoc(dst: []u8, page: usize, block: usize) void {
    wr64(dst, 0, @intCast(page));
    wr64(dst, 8, @intCast(block));
}
fn makeRef(pos: TextPos) TextRef {
    if (pos.len == 0) return .{};
    // The pool's text bytes start 8 bytes after the reader's pool base
    // (subheader + signature): SAS's first-entry header occupies that gap.
    const off: usize = @as(usize, pos.used) + 8;
    return .{ .index = 0, .off = @intCast(off), .len = pos.len };
}

fn addText(a: std.mem.Allocator, pool: *TextPool, text: []const u8) !TextPos {
    if (text.len == 0) return .{};
    if (text.len > std.math.maxInt(u16)) return error.Unsupported;
    const padded = (text.len + 3) / 4 * 4;
    const used = pool.data.items.len;
    if (used + padded > w_pool_max) return error.Unsupported;
    try pool.data.appendSlice(a, text);
    try pool.data.appendNTimes(a, 0, padded - text.len);
    return .{ .used = @intCast(used), .len = @intCast(text.len) };
}

fn parseFormatSpec(text: []const u8) FormatSpec {
    var i: usize = 0;
    var is_char = false;
    if (text.len > 0 and text[0] == '$') {
        is_char = true;
        i = 1;
    }
    const name_start = i;
    while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
    var name_end = i;
    while (name_end > name_start and std.ascii.isDigit(text[name_end - 1])) name_end -= 1;
    const name = text[name_start..name_end];
    const width = std.fmt.parseInt(usize, text[name_end..i], 10) catch 0;
    var digits: usize = 0;
    if (i < text.len and text[i] == '.') {
        i += 1;
        const d_start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        digits = std.fmt.parseInt(usize, text[d_start..i], 10) catch 0;
    }
    return .{
        .name = name,
        .is_char = is_char,
        .width = @intCast(@min(width, 65535)),
        .digits = @intCast(@min(digits, 65535)),
    };
}

fn formatNameInto(buf: []u8, spec: FormatSpec) []const u8 {
    var n: usize = 0;
    if (spec.is_char and buf.len > 0) {
        buf[0] = '$';
        n = 1;
    }
    const count = @min(spec.name.len, buf.len - n);
    // SAS 9.4 stores the base name in uppercase even for lowercase
    // source tokens. PROC COMPARE checks the stored case.
    _ = std.ascii.upperString(buf[n .. n + count], spec.name[0..count]);
    n += count;
    return buf[0..n];
}

/// Rebuild the full format/informat string from the file's base name and the
/// COLUMN_FORMAT width/decimal fields. Real SAS files store only the base name
/// in the text pool ("MMDDYY" + width 10), while a hand-built older fixture
/// may already contain the full spec ("BEST12."). Preserve the latter, and
/// append the width/digits when the pool carries only a base name. This is what
/// keeps metadata alive on an encrypted write→read round trip, where there is
/// no `.labels` sidecar to restore it.
fn fullFormatName(a: std.mem.Allocator, name: []const u8, width: usize, digits: usize) Error![]const u8 {
    // A numeric 4. or 8.2 has no text-pool name, only width/digits.
    if (name.len == 0 and width == 0) return "";
    const spec = parseFormatSpec(name);
    if (spec.width > 0 or spec.digits > 0 or std.mem.indexOfScalar(u8, name, '.') != null) {
        return try a.dupe(u8, name);
    }
    if (width == 0 and digits == 0) return try a.dupe(u8, name);
    var buf: [96]u8 = undefined;
    if (name.len > buf.len - 12) return try a.dupe(u8, name);
    @memcpy(buf[0..name.len], name);
    var n = name.len;
    if (width > 0) {
        const w = std.fmt.bufPrint(buf[n..], "{d}", .{width}) catch return try a.dupe(u8, name);
        n += w.len;
        if (digits > 0) {
            const d = std.fmt.bufPrint(buf[n..], ".{d}", .{digits}) catch return try a.dupe(u8, name);
            n += d.len;
        } else {
            buf[n] = '.';
            n += 1;
        }
    } else if (digits > 0) {
        const d = std.fmt.bufPrint(buf[n..], ".{d}", .{digits}) catch return try a.dupe(u8, name);
        n += d.len;
    }
    return try a.dupe(u8, buf[0..n]);
}

fn nameNeedsQuoting(name: []const u8) bool {
    if (name.len == 0) return false;
    const first = name[0];
    if (!(std.ascii.isAlphabetic(first) or first == '_')) return true;
    for (name[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return true;
    }
    return false;
}

fn isPrime(n: usize) bool {
    if (n < 2) return false;
    var i: usize = 2;
    while (i * i <= n) : (i += 1) {
        if (n % i == 0) return false;
    }
    return true;
}
fn nextPrime(n: usize) usize {
    if (n <= 2) return 2;
    var x = n;
    if (x % 2 == 0) x += 1;
    while (!isPrime(x)) x += 2;
    return x;
}
fn hashName(name: []const u8) u32 {
    var hash: u32 = 0;
    var i: usize = 0;
    while (i < name.len) : (i += 4) {
        var word: u32 = 0;
        var j: usize = 0;
        while (j < 4 and i + j < name.len) : (j += 1) {
            var c = name[i + j];
            if (c < 0x80 and c >= 'a' and c <= 'z') c -= 32;
            word |= @as(u32, c) << @intCast(8 * j);
        }
        hash ^= word;
    }
    return hash;
}

fn pieceTypeFlag(kind: PieceKind) u8 {
    return switch (kind) {
        .col_text, .col_name, .col_attr, .col_list => 1,
        else => 0,
    };
}

fn fillColSize(dst: []u8, ncol: usize) void {
    writeSig(dst, sig_col_size);
    wr64(dst, 8, @intCast(ncol));
}

fn fillColName(dst: []u8, ncol: usize, pos: []const TextPos, ranks: []const u8) void {
    writeSig(dst, sig_col_name);
    wr16(dst, 8, dst.len - 20);
    for (0..ncol) |i| {
        writeTextRef(dst[16 + i * 8 ..], makeRef(pos[i]));
        if (ranks.len != 0) dst[16 + i * 8 + 6] = ranks[i];
    }
}

fn fillColAttr(dst: []u8, ds: *const Dataset, ncol: usize, offs: []const usize, widths: []const usize) void {
    writeSig(dst, sig_col_attr);
    wr16(dst, 8, dst.len - 20);
    for (0..ncol) |i| {
        const e = dst[16 + i * 16 ..];
        const c = ds.columns.items[i];
        wr64(e, 0, @intCast(offs[i]));
        wr32(e, 8, widths[i]);
        const flag: u16 = if (nameNeedsQuoting(c.name)) 0x0C00 else if (c.name.len <= 8) 0x0400 else 0x0800;
        wr16(e, 12, flag);
        e[14] = if (c.type == .char) 2 else 1;
    }
}

fn fillColText(dst: []u8, pool_data: []const u8) void {
    writeSig(dst, sig_col_text);
    wr16(dst, 8, dst.len - 20);
    @memcpy(dst[16 .. 16 + pool_data.len], pool_data);
}

fn fillColFormat(dst: []u8, fmt_ref: TextRef, inf_ref: TextRef, label_ref: TextRef, fmt_w: u16, fmt_d: u16, inf_w: u16, inf_d: u16) void {
    writeSig(dst, sig_col_format);
    wr16(dst, 24, fmt_w);
    wr16(dst, 26, fmt_d);
    wr16(dst, 28, inf_w);
    wr16(dst, 30, inf_d);
    writeTextRef(dst[40..46], inf_ref);
    writeTextRef(dst[46..52], fmt_ref);
    writeTextRef(dst[52..58], label_ref);
}

fn fillColList(dst: []u8, table: []const i16, bucket_count: usize, ncol: usize) void {
    writeSig(dst, sig_col_list);
    wr16(dst, 8, dst.len - 20);
    wr64(dst, 16, dst.len - 20 - 8);
    wr16(dst, 24, ncol);
    wr16(dst, 26, bucket_count);
    wr16(dst, 28, 1);
    wr16(dst, 30, ncol);
    for (table, 0..) |v, i| {
        std.mem.writeInt(u16, dst[38 + 2 * i ..][0..2], @bitCast(v), .little);
    }
}

fn fillRowSize(dst: []u8, info: RowSizeInfo) void {
    writeSig(dst, sig_row_size);
    wr64(dst, 8, 0xF0);
    wr64(dst, 16, @intCast(info.nsub_total + 2));
    wr64(dst, 32, 0x00223011);
    wr64(dst, 40, @intCast(info.row_len));
    wr64(dst, 48, @intCast(info.row_count));
    wr64(dst, 72, @intCast(info.formats_on_first_page));
    wr64(dst, 88, @intCast(info.hash_payload_size));
    wr64(dst, 96, @intCast(info.name_len_sum));
    wr64(dst, 104, @intCast(info.page_size));
    wr64(dst, 120, @intCast(info.max_rows_on_mix));
    @memset(dst[128..144], 0xFF);
    wr32(dst, 440, @intCast(info.first_page_number));
    writeLoc(dst[512..528], 1, 2);
    writeLoc(dst[528..544], 1, info.last_meta_position);
    writeLoc(dst[544..560], info.loc2_page, info.loc2_block);
    writeLoc(dst[560..576], info.loc3_page, info.loc3_block);
    writeLoc(dst[576..592], 1, info.first_format_position);
    writeTextRef(dst[672..678], .{ .index = 0, .off = 8, .len = 4 });
    writeTextRef(dst[678..684], info.label_ref);
    writeTextRef(dst[684..690], info.dstype_ref);
    writeTextRef(dst[690..696], .{});
    writeTextRef(dst[696..702], info.blank_ref);
    writeTextRef(dst[702..708], info.creator_ref);
    wr16(dst, 744, 4);
    wr16(dst, 746, 1);
    wr16(dst, 748, 1);
    wr16(dst, 750, info.max_name_len);
    wr16(dst, 752, info.max_label_len);
    if (info.sort_count != 0) {
        // Sorted files repeat the metadata count at ROW_SIZE +112.
        wr64(dst, 112, @intCast(info.nsub_total + 2));
        wr16(dst, 756, 2);
        wr16(dst, 758, 2 | info.sort_flags);
        wr16(dst, 760, info.sort_count);
    }
    wr16(dst, 766, info.rows_per_data_page);
    wr64(dst, 776, @intCast(info.row_count));
    dst[795] = @intCast(info.mix_padding);
}

fn fillCounts(dst: []u8, info: CountsInfo) void {
    writeSig(dst, 0xFFFFFC00);
    const tracked = [_]u32{
        sig_col_attr, sig_col_text, sig_col_name, sig_col_list,
        0xFFFFFFFB, 0xFFFFFFFA, 0xFFFFFFF9,
    };
    wr64(dst, 8, @intCast(info.max_payload));
    wr64(dst, 16, @intCast(info.types_present));
    wr16(dst, 24, tracked.len);
    wr64(dst, 112, 1804);
    var base: usize = 120;
    for (tracked, 0..) |sig, i| {
        writeSig(dst[base .. base + 8], sig);
        writeLoc(dst[base + 8 .. base + 24], info.positions[i].page, info.positions[i].pos);
        writeLoc(dst[base + 24 .. base + 40], info.positions[i].page, info.positions[i].pos);
        base += 40;
    }
}

fn writeRow(page: []u8, row_offset: usize, row: []const Value, ds: *const Dataset, offs: []const usize, widths: []const usize) void {
    for (ds.columns.items, 0..) |c, ci| {
        const co = row_offset + offs[ci];
        if (c.type == .char) {
            const s = switch (row[ci]) {
                .str => |v| v,
                .num => "",
            };
            const n = @min(s.len, widths[ci]);
            @memcpy(page[co..][0..n], s[0..n]);
            @memset(page[co + n ..][0 .. widths[ci] - n], ' ');
        } else {
            const x: f64 = switch (row[ci]) {
                .num => |v| v,
                .str => std.math.nan(f64),
            };
            // On little-endian files, short numerics omit the low bytes.
            const width = widths[ci];
            var le: [8]u8 = undefined;
            std.mem.writeInt(u64, &le, encodeNumber(x), .little);
            @memcpy(page[co..][0..width], le[8 - width ..]);
        }
    }
}

const RowLayout = struct {
    offs: []usize,
    widths: []usize,
    row_len: usize,
};

/// Compute the on-disk row layout shared by the in-memory writer and the
/// streaming writer: naturally aligned 8/4-byte numerics first, then other
/// numeric widths and characters. Character widths use the declared length and
/// widen to the longest stored cell, so the streaming writer's schema-only
/// Dataset keeps the declared widths.
fn computeRowLayout(a: std.mem.Allocator, ds: *const Dataset) Error!RowLayout {
    const ncol = ds.columns.items.len;
    if (ncol > max_writer_columns) return error.Unsupported;
    const widths = try a.alloc(usize, ncol);
    errdefer a.free(widths);
    const offs = try a.alloc(usize, ncol);
    errdefer a.free(offs);
    var row_len: usize = 0;
    for ([_]usize{ 8, 4, 1 }) |alignment| {
        for (ds.columns.items, 0..) |c, i| {
            if (c.type != .num) continue;
            const width = c.len orelse 8;
            if (width < 3 or width > 8) return error.Unsupported;
            const align_to = if (width == 8 or width == 4) width else 1;
            if (align_to != alignment) continue;
            widths[i] = width;
            offs[i] = row_len;
            row_len = std.math.add(usize, row_len, width) catch return error.Unsupported;
        }
    }
    const has_numeric = row_len > 0;
    for (ds.columns.items, 0..) |c, i| {
        if (c.type == .char) {
            var w: usize = @max(c.len orelse 0, 1);
            for (ds.rows.items) |r| switch (r[i]) {
                .str => |s| w = @max(w, s.len),
                .num => {},
            };
            widths[i] = w;
            offs[i] = row_len;
            row_len = std.math.add(usize, row_len, w) catch return error.Unsupported;
        }
    }
    if (row_len > w_max_page_size - w_phs) return error.Unsupported;
    if (has_numeric) row_len = align8(row_len);
    if (row_len == 0) return error.Unsupported;
    return .{ .offs = offs, .widths = widths, .row_len = row_len };
}

pub fn write(a: std.mem.Allocator, ds: *const Dataset) Error![]u8 {
    return writeWithOptions(a, ds, .{});
}

pub fn writeWithOptions(a: std.mem.Allocator, ds: *const Dataset, opts: WriteOptions) Error![]u8 {
    const ncol = ds.columns.items.len;
    if (ncol == 0) return error.Unsupported;
    const nrows = ds.rowCount();
    if (opts.encryption != .none and opts.credential == null) return error.KeyRequired;

    const cr = ds.crdate orelse 0.0;
    if (!std.math.isFinite(cr)) return error.Unsupported;
    const md = ds.modate orelse cr;
    if (!std.math.isFinite(md)) return error.Unsupported;

    const layout = try computeRowLayout(a, ds);
    defer a.free(layout.widths);
    defer a.free(layout.offs);
    const widths = layout.widths;
    const offs = layout.offs;

    const keys = ds.sorted_by orelse &.{};
    const ranks = try a.alloc(u8, if (keys.len == 0) 0 else ncol);
    defer a.free(ranks);
    @memset(ranks, 0);
    var sort_count: usize = 0;
    for (keys) |key| {
        const ci = ds.indexOf(key.name) orelse break;
        if (ranks[ci] != 0) continue;
        if (sort_count == Dataset.max_sort_rank) break;
        sort_count += 1;
        ranks[ci] = @intCast(sort_count);
        if (key.desc) ranks[ci] |= 0x80;
    }
    var sort_flags: u8 = 0;
    if (sort_count == keys.len) {
        if (ds.sorted_nodupkey) sort_flags |= 0x80;
        if (ds.sorted_noduprec) sort_flags |= 0x40;
    }

    const row_len = layout.row_len;

    // Text pool: first-entry + blank + type + creator + file label, then for
    // each column name/label/informat/format.
    var pool = TextPool{};
    defer pool.data.deinit(a);

    const first_entry = [_]u8{ 0, 0, 0, 20 };
    _ = try addText(a, &pool, &first_entry);
    const blank_bytes = [_]u8{' '} ** 8;
    const blank_pos = try addText(a, &pool, &blank_bytes);
    var type_bytes = [_]u8{' '} ** 8;
    if (ds.ds_type) |t| {
        for (0..@min(t.len, 8)) |i| {
            const ch = t[i];
            type_bytes[i] = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
        }
    }
    const type_pos = try addText(a, &pool, &type_bytes);
    const creator_bytes = "DATASTEP";
    _ = try addText(a, &pool, creator_bytes);

    var file_label_ref = TextRef{};
    if (ds.label) |l| if (l.len > 0) {
        file_label_ref = makeRef(try addText(a, &pool, l));
    };

    const name_pos = try a.alloc(TextPos, ncol);
    defer a.free(name_pos);
    const label_pos = try a.alloc(TextPos, ncol);
    defer a.free(label_pos);
    const inf_pos = try a.alloc(TextPos, ncol);
    defer a.free(inf_pos);
    const fmt_pos = try a.alloc(TextPos, ncol);
    defer a.free(fmt_pos);
    const inf_w = try a.alloc(u16, ncol);
    defer a.free(inf_w);
    const inf_d = try a.alloc(u16, ncol);
    defer a.free(inf_d);
    const fmt_w = try a.alloc(u16, ncol);
    defer a.free(fmt_w);
    const fmt_d = try a.alloc(u16, ncol);
    defer a.free(fmt_d);
    for (name_pos) |*p| p.* = .{};
    for (label_pos) |*p| p.* = .{};
    for (inf_pos) |*p| p.* = .{};
    for (fmt_pos) |*p| p.* = .{};
    for (inf_w) |*p| p.* = 0;
    for (inf_d) |*p| p.* = 0;
    for (fmt_w) |*p| p.* = 0;
    for (fmt_d) |*p| p.* = 0;

    var max_name_len: usize = 0;
    var max_label_len: usize = 0;
    var name_len_sum: usize = 0;
    var fmt_buf: [64]u8 = undefined;
    for (ds.columns.items, 0..) |c, i| {
        name_pos[i] = try addText(a, &pool, c.name);
        name_len_sum += c.name.len;
        max_name_len = @max(max_name_len, c.name.len);
        if (c.label) |l| if (l.len > 0) {
            label_pos[i] = try addText(a, &pool, l);
            max_label_len = @max(max_label_len, l.len);
        };
        if (c.informat) |inf| {
            const spec = parseFormatSpec(inf);
            inf_w[i] = spec.width;
            inf_d[i] = spec.digits;
            const name = formatNameInto(&fmt_buf, spec);
            if (name.len > 0) inf_pos[i] = try addText(a, &pool, name);
        }
        if (c.format) |f| {
            const spec = parseFormatSpec(f);
            fmt_w[i] = spec.width;
            fmt_d[i] = spec.digits;
            const name = formatNameInto(&fmt_buf, spec);
            if (name.len > 0) fmt_pos[i] = try addText(a, &pool, name);
        }
    }

    const col_text_len = 28 + pool.data.items.len;
    if (col_text_len > 65535) return error.Unsupported;

    // Optional column-name hash table for multi-column files.
    var hash_table: []i16 = &.{};
    defer if (hash_table.len > 0) a.free(hash_table);
    var bucket_count: usize = 0;
    if (ncol >= 2) {
        const raw_bucket: usize = @intFromFloat(@as(f64, @floatFromInt(ncol)) * 1.3);
        bucket_count = nextPrime(raw_bucket);
        hash_table = try a.alloc(i16, bucket_count);
        @memset(hash_table, 0);
        for (ds.columns.items, 0..) |c, i| {
            const hash = hashName(c.name);
            const bc: u32 = @intCast(bucket_count);
            var probe: u32 = (hash / bc) % bc;
            if (probe == 0) probe = 1;
            var bucket: u32 = hash % bc;
            var step: usize = 0;
            while (step < bucket_count) : (step += 1) {
                const current = hash_table[bucket];
                if (current == 0) {
                    hash_table[bucket] = @intCast(i + 1);
                    break;
                }
                if (current > 0) hash_table[bucket] = -current;
                bucket = (bucket + probe) % bc;
            }
        }
    }
    const col_list_len: usize = if (ncol >= 2) 50 + 2 * bucket_count else 0;
    if (col_list_len > 65535) return error.Unsupported;
    const hash_payload_size: usize = if (ncol >= 2) col_list_len - 28 else 0;

    const col_name_len = 28 + 8 * ncol;
    const col_attr_len = 28 + 16 * ncol;
    if (col_name_len > 65535 or col_attr_len > 65535) return error.Unsupported;

    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(a);
    try pieces.append(a, .{ .kind = .row_size, .len = 808, .index = 0 });
    try pieces.append(a, .{ .kind = .col_size, .len = 24, .index = 0 });
    try pieces.append(a, .{ .kind = .counts, .len = 600, .index = 0 });
    try pieces.append(a, .{ .kind = .col_text, .len = col_text_len, .index = 0 });
    try pieces.append(a, .{ .kind = .col_name, .len = col_name_len, .index = 0 });
    try pieces.append(a, .{ .kind = .col_attr, .len = col_attr_len, .index = 0 });
    if (ncol >= 2) try pieces.append(a, .{ .kind = .col_list, .len = col_list_len, .index = 0 });
    for (0..ncol) |i| try pieces.append(a, .{ .kind = .col_format, .len = 64, .index = i });

    var sum_len: usize = 0;
    var max_payload: usize = 0;
    var first_format_position: usize = 0;
    var text_pos1: usize = 0;
    var name_pos1: usize = 0;
    var attr_pos1: usize = 0;
    var list_pos1: usize = 0;
    for (pieces.items, 0..) |p, i| {
        sum_len += p.len;
        const pos1 = i + 1;
        switch (p.kind) {
            .col_text => {
                text_pos1 = pos1;
                max_payload = @max(max_payload, p.len - 20);
            },
            .col_name => {
                name_pos1 = pos1;
                max_payload = @max(max_payload, p.len - 20);
            },
            .col_attr => {
                attr_pos1 = pos1;
                max_payload = @max(max_payload, p.len - 20);
            },
            .col_list => {
                list_pos1 = pos1;
                max_payload = @max(max_payload, p.len - 20);
            },
            .col_format => if (first_format_position == 0) {
                first_format_position = pos1;
            },
            else => {},
        }
    }

    const nreal = pieces.items.len;
    const nsub_total = nreal + 1; // includes the terminating pointer
    if (nsub_total > 65535) return error.Unsupported;
    const row_start_unpadded = w_phs + nsub_total * w_sps;
    const row_start = align8(row_start_unpadded);
    const mix_padding = 1 + (row_start - row_start_unpadded);
    const required = row_start + sum_len + @as(usize, if (nrows > 0) row_len + 1 else 1);
    var page_size = w_min_page_size;
    if (opts.min_page_size) |min_size| {
        const target = @max(w_min_page_size, min_size);
        while (page_size < target) {
            page_size *= 2;
            if (page_size > w_max_page_size) return error.Unsupported;
        }
    }
    while (page_size < required) {
        page_size *= 2;
        if (page_size > w_max_page_size) return error.Unsupported;
    }

    const bytes_for_rows = if (page_size > row_start + sum_len) page_size - row_start - sum_len else 0;
    var max_rows_on_mix = (8 * bytes_for_rows) / (8 * row_len + 1);
    if (max_rows_on_mix > 65535 - nsub_total) max_rows_on_mix = 65535 - nsub_total;
    const rows_on_mix = @min(nrows, max_rows_on_mix);
    const rows_per_data_page = @min((8 * (page_size - w_phs)) / (8 * row_len + 1), 65535);
    if (nrows > rows_on_mix and rows_per_data_page == 0) return error.Unsupported;
    const data_pages = if (nrows > rows_on_mix)
        (nrows - rows_on_mix + rows_per_data_page - 1) / rows_per_data_page
    else
        0;
    const page_count = 1 + data_pages;

    var loc2_page: usize = 0;
    var loc2_block: usize = 0;
    var loc3_page: usize = 0;
    var loc3_block: usize = 0;
    if (nrows == 0) {
        loc2_block = 3;
        loc3_block = 3;
    } else if (rows_on_mix == 0) {
        loc2_page = 2;
        loc2_block = 1;
        var last_index = (nrows - rows_on_mix) % rows_per_data_page;
        if (last_index == 0) last_index = rows_per_data_page;
        loc3_page = page_count;
        loc3_block = last_index;
    } else if (nrows == rows_on_mix) {
        loc2_page = 1;
        loc2_block = nreal + 2;
        loc3_page = 1;
        loc3_block = nreal + 1 + rows_on_mix;
    } else {
        loc2_page = 1;
        loc2_block = nreal + 2;
        var last_index = (nrows - rows_on_mix) % rows_per_data_page;
        if (last_index == 0) last_index = rows_per_data_page;
        loc3_page = page_count;
        loc3_block = last_index;
    }

    const header_len = page_size;
    const file_len = header_len + page_count * page_size;
    var buf = try a.alloc(u8, file_len);
    errdefer a.free(buf);
    @memset(buf, 0);

    var aes2_field = [_]u8{0} ** 32;
    const rand_io = std.Io.Threaded.global_single_threaded.io();
    if (opts.encryption == .aes2) std.Io.randomSecure(rand_io, &aes2_field) catch return error.Unsupported;
    var mask_bytes: [4]u8 = undefined;
    std.Io.randomSecure(rand_io, &mask_bytes) catch return error.Unsupported;
    var page_mask = std.mem.readInt(u32, &mask_bytes, .little);
    if (page_mask == 0) page_mask = 1;

    // Header.
    @memcpy(buf[0..32], &magic);
    @memcpy(buf[0x20..0x54], &header_mid);
    buf[70] = ds.encoding orelse Dataset.session_encoding;
    @memcpy(buf[0x54..0x5c], "SAS FILE");
    @memset(buf[0x5c..0x7c], ' ');
    var tname = ds.name;
    if (std.mem.lastIndexOfScalar(u8, tname, '.')) |dot| tname = tname[dot + 1 ..];
    if (tname.len == 0) tname = "DATASET";
    const tname_len = @min(tname.len, 32);
    for (0..tname_len) |i| {
        const ch = tname[i];
        buf[0x5c + i] = if (ch >= 'a' and ch <= 'z') ch - 32 else ch;
    }
    @memcpy(buf[0x9c..0xa4], "DATA    ");
    wrF64(buf, 0xa8, cr);
    wrF64(buf, 0xb0, md);
    wr32(buf, 0xc8, header_len);
    wr32(buf, 0xcc, page_size);
    wr64(buf, 0xd0, @intCast(page_count));
    @memcpy(buf[0xe0..0xe8], "9.0401M9");
    @memcpy(buf[0xe8..0xed], "Linux");
    @memcpy(buf[0xf8..0x108], "5.14.0-741.22.1.");
    @memcpy(buf[0x118..0x11e], "x86_64");

    const bits: u64 = @bitCast(cr);
    const low: u32 = @truncate(bits);
    var low_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &low_bytes, low, .little);
    const noe = [4]u8{ 0x4c, 0x4e, 0x6f, 0x65 };
    var check_bytes: [4]u8 = undefined;
    for (0..4) |i| check_bytes[i] = low_bytes[i] ^ noe[i];
    @memcpy(buf[0x128..0x12c], &low_bytes);
    for (0..3) |i| @memcpy(buf[0x12c + 4 * i .. 0x130 + 4 * i], &check_bytes);
    switch (opts.encryption) {
        .none => {},
        .aes => @memcpy(buf[0x140..0x148], aes_marker),
        .aes2 => @memcpy(buf[0x140..0x148], aes2_marker),
    }
    wr32(buf, 0x148, page_mask);
    wrF64(buf, 0x150, cr);
    if (opts.encryption == .aes2) @memcpy(buf[0x7c..0x9c], &aes2_field);

    // MIX metadata page 0.
    const meta = buf[header_len .. header_len + page_size];
    wr32(meta, 0, page_mask ^ 1);
    wr16(meta, 32, page_mix);
    wr16(meta, 34, nsub_total + rows_on_mix);
    wr16(meta, 36, nsub_total);
    var data_off = page_size;
    for (pieces.items, 0..) |p, pi| {
        data_off -= p.len;
        const ptr = meta[w_phs + pi * w_sps ..];
        wr64(ptr, 0, @intCast(data_off));
        wr64(ptr, 8, @intCast(p.len));
        ptr[16] = 0;
        ptr[17] = pieceTypeFlag(p.kind);
        const dst = meta[data_off..][0..p.len];
        switch (p.kind) {
            .row_size => fillRowSize(dst, .{
                .sort_count = sort_count,
                .sort_flags = sort_flags,
                .row_len = row_len,
                .row_count = nrows,
                .page_size = page_size,
                .nsub_total = nsub_total,
                .formats_on_first_page = ncol,
                .hash_payload_size = hash_payload_size,
                .name_len_sum = name_len_sum,
                .max_rows_on_mix = max_rows_on_mix,
                .rows_per_data_page = rows_per_data_page,
                .page_count = page_count,
                .first_page_number = page_mask ^ 1,
                .first_format_position = first_format_position,
                .last_meta_position = nreal,
                .loc2_page = loc2_page,
                .loc2_block = loc2_block,
                .loc3_page = loc3_page,
                .loc3_block = loc3_block,
                .max_name_len = max_name_len,
                .max_label_len = max_label_len,
                .mix_padding = mix_padding,
                .label_ref = file_label_ref,
                .dstype_ref = makeRef(type_pos),
                .blank_ref = makeRef(blank_pos),
                .creator_ref = .{ .index = 0, .off = 28, .len = 8 },
            }),
            .col_size => fillColSize(dst, ncol),
            .counts => fillCounts(dst, .{
                .max_payload = max_payload,
                .types_present = 3 + @as(usize, if (ncol >= 2) 1 else 0),
                .positions = .{
                    .{ .page = 1, .pos = attr_pos1 },
                    .{ .page = 1, .pos = text_pos1 },
                    .{ .page = 1, .pos = name_pos1 },
                    .{ .page = if (list_pos1 > 0) 1 else 0, .pos = list_pos1 },
                    .{}, .{}, .{},
                },
            }),
            .col_text => fillColText(dst, pool.data.items),
            .col_name => fillColName(dst, ncol, name_pos, ranks),
            .col_attr => fillColAttr(dst, ds, ncol, offs, widths),
            .col_list => fillColList(dst, hash_table, bucket_count, ncol),
            .col_format => fillColFormat(
                dst,
                makeRef(fmt_pos[p.index]),
                makeRef(inf_pos[p.index]),
                makeRef(label_pos[p.index]),
                fmt_w[p.index],
                fmt_d[p.index],
                inf_w[p.index],
                inf_d[p.index],
            ),
        }
    }
    // Terminating pointer on every metadata page.
    {
        const ptr = meta[w_phs + nreal * w_sps ..];
        wr64(ptr, 0, @intCast(data_off));
        wr64(ptr, 8, 0);
        ptr[16] = 1; // compression/terminator flag
        ptr[17] = 0;
    }
    const meta_used = w_phs + nsub_total * w_sps + sum_len + rows_on_mix * row_len + (rows_on_mix + 7) / 8;
    wr64(meta, 24, @intCast(if (meta_used < page_size) page_size - meta_used else 0));
    for (0..rows_on_mix) |r| {
        writeRow(meta, row_start + r * row_len, ds.rows.items[r], ds, offs, widths);
    }

    // Remaining rows on DATA pages.
    var written = rows_on_mix;
    for (0..data_pages) |dp| {
        const page = buf[header_len + (1 + dp) * page_size ..][0..page_size];
        const on_page = @min(rows_per_data_page, nrows - written);
        wr32(page, 0, page_mask ^ @as(u32, @intCast(dp + 2)));
        wr16(page, 32, page_data);
        wr16(page, 34, on_page);
        wr16(page, 36, 0);
        const used = w_phs + on_page * row_len + (on_page + 7) / 8;
        wr64(page, 24, @intCast(if (used < page_size) page_size - used else 0));
        for (0..on_page) |r| {
            writeRow(page, w_phs + r * row_len, ds.rows.items[written + r], ds, offs, widths);
        }
        written += on_page;
    }

    if (opts.encryption != .none) {
        const cred = opts.credential.?;
        var pkey: Crypto.PageKey = undefined;
        Crypto.derivePageKey(opts.encryption, cred.slice(), cr, &aes2_field, &pkey) catch |e| return switch (e) {
            error.InvalidKey => error.KeyRequired,
            error.InvalidTimestamp, error.InvalidLength, error.DerivationFailed => error.Unsupported,
        };
        defer Crypto.wipe(&pkey.key);
        var pg: usize = 0;
        while (pg < page_count) : (pg += 1) {
            const page = buf[header_len + pg * page_size ..][0..page_size];
            Crypto.aes256CbcEncrypt(pkey.key, pkey.iv, page, page) catch return error.Unsupported;
        }
    }

    return buf;
}

/// Streaming reader for an uncompressed, unencrypted `.sas7bdat` file. The
/// header and metadata pages are read once; observation pages are read one at a
/// time into a single reusable buffer. `setProjection` selects original column
/// indices and makes `nextRawRow` decode only those columns into packed
/// fixed-stride cells (numeric 8-byte f64, character declared width).
pub const StreamReader = struct {
    allocator: std.mem.Allocator,
    meta_arena: std.heap.ArenaAllocator,
    io: std.Io,
    file: std.Io.File,
    file_open: bool = true,
    layout: Layout,
    metadata: Metadata,
    page_buf: []u8,
    page_size: usize,
    proj_cols: []usize,
    raw_row_bytes: usize = 0,
    row_scratch: []u8,
    cur_page: usize = 0,
    page_start: usize = 0,
    page_rows: usize = 0,
    page_row: usize = 0,
    rows_emitted: usize = 0,
    geometry: Geometry = .{},

    // Learn the common fixed-page layout while reading metadata. The final
    // page may be short. Other layouts can still skip whole pages by count.
    const Geometry = struct {
        first: usize = 0,
        stride: usize = 0,
        last: usize = 0,
        tail: usize = 0,
        regular: bool = true,

        fn observe(g: *Geometry, pg: usize, count: usize) void {
            if (count == 0) return;
            if (g.stride == 0) {
                g.first = pg;
                g.stride = count;
            } else if (pg != g.last + 1 or g.tail != g.stride or count > g.stride) g.regular = false;
            g.last = pg;
            g.tail = count;
        }
    };

    pub const ColumnInfo = struct {
        name: []const u8,
        is_char: bool,
        file_off: usize,
        file_width: usize,
        raw_width: usize,
    };

    const PageRows = struct { start: usize, count: usize };

    fn pageRows(page: []const u8, lay: Layout) !?PageRows {
        const block = rd16(page, lay.phl + 2);
        switch (rd16(page, lay.phl)) {
            page_data => return .{ .start = lay.phl + 8, .count = block },
            page_mix => {
                const nsub = rd16(page, lay.phl + 4);
                if (block < nsub) return error.Damaged;
                const start = std.mem.alignForward(usize, lay.phl + 8 + nsub * lay.spl, 8);
                if (start > page.len) return error.Damaged;
                return .{ .start = start, .count = block - nsub };
            },
            else => return null,
        }
    }

    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8, name: []const u8) !StreamReader {
        return openInternal(allocator, io, path, name, false);
    }

    /// Check the old file without consuming rows. Normal input readers
    /// still report late page damage when they reach the damaged page.
    pub fn checkReplacement(allocator: std.mem.Allocator, io: std.Io, path: []const u8, name: []const u8) !void {
        var reader = try openInternal(allocator, io, path, name, true);
        reader.deinit();
    }

    fn openInternal(allocator: std.mem.Allocator, io: std.Io, path: []const u8, name: []const u8, check_rows: bool) !StreamReader {
        var file = try std.Io.Dir.cwd().openFile(io, path, .{});
        errdefer file.close(io);

        var probe: [288]u8 = undefined;
        if (try file.readPositionalAll(io, &probe, 0) < probe.len) return error.NotSas7bdat;
        if (!std.mem.eql(u8, probe[0..32], &magic)) return error.NotSas7bdat;
        const a1: usize = if (probe[35] == 0x33) 4 else 0;
        const header_len = rd32(&probe, 196 + a1);
        if (header_len == 0 or header_len > w_max_page_size) return error.Damaged;

        const header = try allocator.alloc(u8, header_len);
        defer allocator.free(header);
        if (try file.readPositionalAll(io, header, 0) != header_len) return error.Damaged;
        const lay = try parseLayout(header);
        if ((try encryptionFromLayout(header, lay)) != .none) return error.KeyRequired;
        if (lay.page_size < lay.phl + 8) return error.Damaged;

        const file_size = (try file.stat(io)).size;
        const pages_bytes = std.math.mul(usize, lay.page_count, lay.page_size) catch return error.Damaged;
        const required = std.math.add(usize, lay.header_len, pages_bytes) catch return error.Damaged;
        if (file_size < @as(u64, @intCast(required))) return error.Damaged;

        const page_buf = try allocator.alloc(u8, lay.page_size);
        errdefer allocator.free(page_buf);

        var meta_image: std.ArrayList(u8) = .empty;
        defer meta_image.deinit(allocator);
        try meta_image.appendSlice(allocator, header);
        var meta_pages: usize = 0;
        var available: usize = 0;
        var width_limit: usize = lay.page_size;
        var geometry = Geometry{};
        for (0..lay.page_count) |pg| {
            try @import("engine/cancel.zig").check(.scan);
            const off = lay.header_len + pg * lay.page_size;
            if (try file.readPositionalAll(io, page_buf, off) != lay.page_size) return error.Damaged;
            const info = pageRows(page_buf, lay) catch |err| blk: {
                if (check_rows) return err;
                geometry.regular = false;
                break :blk null;
            };
            if (info) |rows| {
                geometry.observe(pg, rows.count);
                if (check_rows) {
                    available = std.math.add(usize, available, rows.count) catch return error.Damaged;
                    if (rows.count != 0) width_limit = @min(width_limit, (page_buf.len - rows.start) / rows.count);
                }
            }
            if (rd16(page_buf, lay.phl) == page_data) continue;
            try meta_image.appendSlice(allocator, page_buf);
            meta_pages += 1;
        }
        const pc_off = 204 + lay.a1;
        if (lay.u64f) {
            std.mem.writeInt(u64, meta_image.items[pc_off..][0..8], @intCast(meta_pages), .little);
        } else {
            std.mem.writeInt(u32, meta_image.items[pc_off..][0..4], @intCast(meta_pages), .little);
        }
        var meta_lay = lay;
        meta_lay.page_count = meta_pages;

        var meta_arena = std.heap.ArenaAllocator.init(allocator);
        errdefer meta_arena.deinit();
        const md = try parseMetadata(meta_arena.allocator(), meta_image.items, name, meta_lay, true);
        if (check_rows and (available < md.row_count or (available != 0 and md.row_len > width_limit))) return error.Damaged;
        const proj_cols = try allocator.alloc(usize, md.cols.len);
        errdefer allocator.free(proj_cols);
        for (proj_cols, 0..) |*p, i| p.* = i;

        var reader = StreamReader{
            .geometry = geometry,
            .allocator = allocator,
            .meta_arena = meta_arena,
            .io = io,
            .file = file,
            .layout = lay,
            .metadata = md,
            .page_buf = page_buf,
            .page_size = lay.page_size,
            .proj_cols = proj_cols,
            .row_scratch = &.{},
        };
        try reader.setProjection(null);
        return reader;
    }

    pub fn dataset(self: *StreamReader) *const Dataset {
        return self.metadata.ds;
    }

    /// Revisit the same open file and projection after a change of plan.
    /// All reads are positional. The next call must reload the first page.
    pub fn rewind(self: *StreamReader) void {
        self.cur_page = 0;
        self.page_row = 0;
        self.page_rows = 0;
        self.rows_emitted = 0;
    }

    pub fn declaredRowCount(self: *const StreamReader) usize {
        return self.metadata.row_count;
    }

    pub fn pageSize(self: *const StreamReader) usize {
        return self.page_size;
    }

    pub fn sourceColumnCount(self: *const StreamReader) usize {
        return self.metadata.cols.len;
    }

    pub fn sourceColumn(self: *const StreamReader, i: usize) ColumnInfo {
        const c = self.metadata.cols[i];
        return .{
            .name = c.name,
            .is_char = c.is_char,
            .file_off = c.off,
            .file_width = c.width,
            .raw_width = if (c.is_char) c.width else @sizeOf(f64),
        };
    }

    pub fn projectedRawRowBytes(self: *const StreamReader) usize {
        return self.raw_row_bytes;
    }

    pub fn closeFile(self: *StreamReader, io: std.Io) void {
        if (self.file_open) {
            self.file.close(io);
            self.file_open = false;
        }
    }

    pub fn deinit(self: *StreamReader) void {
        self.closeFile(self.io);
        self.allocator.free(self.page_buf);
        self.allocator.free(self.proj_cols);
        if (self.row_scratch.len > 0) self.allocator.free(self.row_scratch);
        self.meta_arena.deinit();
    }

    /// A concatenated SET pins each distinct file and its metadata, but
    /// only the active member needs a page and a decoded row. Rebind with
    /// setProjection before reading again, including for a repeated member.
    pub fn park(self: *StreamReader) void {
        self.allocator.free(self.page_buf);
        self.allocator.free(self.proj_cols);
        self.allocator.free(self.row_scratch);
        self.page_buf = &.{};
        self.proj_cols = &.{};
        self.row_scratch = &.{};
        self.raw_row_bytes = 0;
        self.rewind();
    }

    /// Select source columns to decode, at scan time. `null` selects every
    /// column. Projection order is preserved in `nextRawRow`'s output.
    pub fn setProjection(self: *StreamReader, proj: ?[]const usize) !void {
        const old = self.proj_cols;
        const n = if (proj) |p| p.len else self.metadata.cols.len;
        const new_proj = try self.allocator.alloc(usize, n);
        errdefer self.allocator.free(new_proj);
        var raw_bytes: usize = 0;
        for (0..n) |i| {
            const ci = if (proj) |p| p[i] else i;
            if (ci >= self.metadata.cols.len) return error.SchemaMismatch;
            new_proj[i] = ci;
            const c = self.metadata.cols[ci];
            raw_bytes = std.math.add(usize, raw_bytes, if (c.is_char) c.width else @sizeOf(f64)) catch return error.Damaged;
        }
        const new_scratch = try self.allocator.alloc(u8, raw_bytes);
        errdefer self.allocator.free(new_scratch);
        if (self.page_buf.len == 0) self.page_buf = try self.allocator.alloc(u8, self.page_size);
        if (self.row_scratch.len > 0) self.allocator.free(self.row_scratch);
        self.allocator.free(old);
        self.proj_cols = new_proj;
        self.row_scratch = new_scratch;
        self.raw_row_bytes = raw_bytes;
        self.cur_page = 0;
        self.page_rows = 0;
        self.page_row = 0;
        self.rows_emitted = 0;
    }

    /// Position the next read at a zero-based physical observation. Keep
    /// the current page hot for repeated, adjacent and reverse requests.
    pub fn seekRow(self: *StreamReader, row: usize) !void {
        if (row >= self.metadata.row_count) return error.Damaged;
        const base = self.rows_emitted - self.page_row;
        if (row >= base and row - base < self.page_rows) {
            self.page_row = row - base;
            self.rows_emitted = row;
            return;
        }
        const g = self.geometry;
        if (g.regular and g.stride != 0) {
            if (row / g.stride > g.last - g.first) return error.Damaged;
            self.cur_page = g.first + row / g.stride;
            self.rows_emitted = row - row % g.stride;
        } else if (row < base) {
            self.rewind();
        } else {
            self.rows_emitted = base + self.page_rows;
        }
        while (true) {
            try @import("engine/cancel.zig").check(.scan);
            if (!try self.nextRowsPage()) return error.Damaged;
            if (row - self.rows_emitted < self.page_rows) break;
            self.rows_emitted += self.page_rows;
        }
        self.page_row = row - self.rows_emitted;
        self.rows_emitted = row;
    }

    fn nextRowsPage(self: *StreamReader) !bool {
        while (self.cur_page < self.layout.page_count) {
            const pg = self.cur_page;
            const off = self.layout.header_len + pg * self.layout.page_size;
            if (try self.file.readPositionalAll(self.io, self.page_buf, off) != self.page_size) return error.Damaged;
            // Do not skip the interrupted page on a subsequent read.
            self.cur_page += 1;
            const rows = try pageRows(self.page_buf, self.layout) orelse continue;
            const bytes_needed = std.math.mul(usize, rows.count, self.metadata.row_len) catch return error.Damaged;
            if (bytes_needed > self.page_size - rows.start) return error.Damaged;
            const remaining = self.metadata.row_count -| self.rows_emitted;
            if (remaining == 0) return false;
            if (rows.count == 0) continue;
            self.page_start = rows.start;
            self.page_rows = @min(rows.count, remaining);
            self.page_row = 0;
            return true;
        }
        return false;
    }

    /// Decode the next observation into packed projected cells. Numeric cells
    /// are canonical little-endian f64 bytes; character cells are blank-padded
    /// to their declared width. Returns false at the declared row count.
    pub fn nextRawRow(self: *StreamReader, dst: []u8) !bool {
        if (dst.len != self.raw_row_bytes) return error.SchemaMismatch;
        if (self.rows_emitted >= self.metadata.row_count) return false;
        if (self.page_row >= self.page_rows) {
            if (!try self.nextRowsPage()) return error.Damaged;
        }
        const ro = self.page_start + self.page_row * self.metadata.row_len;
        var out_off: usize = 0;
        for (self.proj_cols) |ci| {
            const c = self.metadata.cols[ci];
            const src = self.page_buf[ro + c.off ..][0..c.width];
            if (c.is_char) {
                @memset(dst[out_off..][0..c.width], ' ');
                @memcpy(dst[out_off..][0..c.width], src);
                out_off += c.width;
            } else {
                const v = readNumber(src);
                std.mem.writeInt(u64, dst[out_off..][0..8], @bitCast(v.num), .little);
                out_off += 8;
            }
        }
        self.page_row += 1;
        self.rows_emitted += 1;
        return true;
    }

    /// Thin boxed-row helper for parity tests and callers that want Values.
    /// Character slices borrow from the reader's scratch row and stay valid
    /// until the next call to nextRow/nextRawRow.
    pub fn nextRow(self: *StreamReader, out: []Value) !bool {
        if (out.len != self.proj_cols.len) return error.SchemaMismatch;
        if (!try self.nextRawRow(self.row_scratch)) return false;
        var off: usize = 0;
        for (self.proj_cols, 0..) |ci, i| {
            const c = self.metadata.cols[ci];
            if (c.is_char) {
                out[i] = .{ .str = std.mem.trimEnd(u8, self.row_scratch[off..][0..c.width], " \x00") };
                off += c.width;
            } else {
                out[i] = .{ .num = readF64(self.row_scratch, off) };
                off += 8;
            }
        }
        return true;
    }
};

/// Streaming writer for a 64-bit `.sas7bdat`. It reuses the existing metadata
/// builder (with an empty schema-only Dataset) to produce the header and MIX
/// metadata page, writes that prefix once, then emits DATA pages from packed
/// raw rows. Row count and page count are patched at finish(), so the same
/// writer supports known and unknown counts without a whole-file buffer.
pub const StreamWriter = struct {
    allocator: std.mem.Allocator,
    prefix: []u8,
    prefix_written: bool = false,
    layout: Layout,
    page_size: usize,
    page_mask: u32,
    row_len: usize,
    file_offs: []usize,
    file_widths: []usize,
    raw_offs: []usize,
    raw_widths: []usize,
    is_num: []bool,
    raw_row_bytes: usize = 0,
    header_page_count_off: usize,
    row_size_off: usize,
    rows_per_data_page: usize,
    page_buf: []u8,
    page_started: bool = false,
    page_index: usize = 1, // 0-based page index of the next DATA page
    row_in_page: usize = 0,
    rows_written: usize = 0,
    pages_written: usize = 0,
    last_page_rows: usize = 0,
    atomic: std.Io.File.Atomic = undefined,
    opened: bool = false,
    finished: bool = false,
    io: std.Io = undefined,

    pub fn prepare(allocator: std.mem.Allocator, ds: *const Dataset) !StreamWriter {
        if (ds.columns.items.len == 0) return error.Unsupported;
        // The prefix is built as a zero-row metadata image; DATA pages are
        // streamed separately by writeRawRow. A schema-only Dataset is required.
        if (ds.rows.items.len != 0) return error.Unsupported;
        const file_layout = try computeRowLayout(allocator, ds);
        errdefer allocator.free(file_layout.offs);
        errdefer allocator.free(file_layout.widths);
        const ncol = ds.columns.items.len;
        const raw_offs = try allocator.alloc(usize, ncol);
        errdefer allocator.free(raw_offs);
        const raw_widths = try allocator.alloc(usize, ncol);
        errdefer allocator.free(raw_widths);
        const is_num = try allocator.alloc(bool, ncol);
        errdefer allocator.free(is_num);
        var raw_len: usize = 0;
        for (ds.columns.items, 0..) |c, i| {
            raw_offs[i] = raw_len;
            raw_widths[i] = if (c.type == .char) file_layout.widths[i] else @sizeOf(f64);
            is_num[i] = c.type == .num;
            raw_len = std.math.add(usize, raw_len, raw_widths[i]) catch return error.Unsupported;
        }

        const min_page = std.math.add(usize, file_layout.row_len, 4096) catch return error.Unsupported;
        const prefix = try writeWithOptions(allocator, ds, .{ .min_page_size = min_page });
        errdefer allocator.free(prefix);
        const pl = try parseLayout(prefix);
        if (!pl.u64f) return error.Unsupported;
        if (prefix.len < pl.header_len + pl.page_size) return error.Damaged;
        const meta = prefix[pl.header_len..][0..pl.page_size];
        const nsub = rd16(meta, pl.phl + 4);
        var rs_soff: ?usize = null;
        for (0..nsub) |i| {
            const ptr = meta[pl.phl + 8 + i * pl.spl ..];
            const soff = rdw(ptr, 0, pl.u64f);
            if (soff + 8 <= pl.page_size and rd32(meta, soff) == sig_row_size) {
                rs_soff = soff;
                break;
            }
        }
        const row_size_soff = rs_soff orelse return error.Damaged;
        const rows_per_page = rd16(meta, row_size_soff + 766);
        if (rows_per_page == 0) return error.Unsupported;
        const page_mask = std.mem.readInt(u32, prefix[pl.page_mask_off..][0..4], .little);
        const page_buf = try allocator.alloc(u8, pl.page_size);
        errdefer allocator.free(page_buf);

        return .{
            .allocator = allocator,
            .prefix = prefix,
            .layout = pl,
            .page_size = pl.page_size,
            .page_mask = page_mask,
            .row_len = file_layout.row_len,
            .file_offs = file_layout.offs,
            .file_widths = file_layout.widths,
            .raw_offs = raw_offs,
            .raw_widths = raw_widths,
            .is_num = is_num,
            .raw_row_bytes = raw_len,
            .header_page_count_off = 204 + pl.a1,
            .row_size_off = pl.header_len + row_size_soff,
            .rows_per_data_page = rows_per_page,
            .page_buf = page_buf,
        };
    }

    pub fn rawRowBytes(self: *const StreamWriter) usize {
        return self.raw_row_bytes;
    }

    pub fn getPageSize(self: *const StreamWriter) usize {
        return self.page_size;
    }

    pub fn metadataBufferBytes(self: *const StreamWriter) usize {
        return self.prefix.len;
    }

    pub fn openAtomic(self: *StreamWriter, io: std.Io, path: []const u8) !void {
        return self.openAtomicPermissions(io, path, .default_file);
    }

    pub fn openAtomicPermissions(self: *StreamWriter, io: std.Io, path: []const u8, permissions: std.Io.File.Permissions) !void {
        if (self.opened or self.finished) return error.Damaged;
        errdefer self.finished = true;
        var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .permissions = permissions });
        errdefer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, self.prefix);
        self.atomic = atomic;
        self.opened = true;
        self.io = io;
        self.allocator.free(self.prefix);
        self.prefix = &.{};
        self.prefix_written = true;
    }

    fn startPage(self: *StreamWriter) !void {
        @memset(self.page_buf, 0);
        const pno: u32 = @intCast(self.page_index + 1);
        std.mem.writeInt(u32, self.page_buf[0..4], self.page_mask ^ pno, .little);
        wr16(self.page_buf, self.layout.phl, page_data);
        wr16(self.page_buf, self.layout.phl + 2, 0);
        wr16(self.page_buf, self.layout.phl + 4, 0);
        self.page_started = true;
        self.row_in_page = 0;
    }

    fn flushPage(self: *StreamWriter) !void {
        if (!self.page_started or self.row_in_page == 0) return;
        const data_start = self.layout.phl + 8;
        const used = data_start + self.row_in_page * self.row_len + (self.row_in_page + 7) / 8;
        if (used > self.page_size) return error.Unsupported;
        wr16(self.page_buf, self.layout.phl + 2, @intCast(self.row_in_page));
        wr64(self.page_buf, 24, @intCast(self.page_size - used));
        try self.atomic.file.writeStreamingAll(self.io, self.page_buf);
        self.pages_written += 1;
        self.last_page_rows = self.row_in_page;
        self.page_index += 1;
        self.row_in_page = 0;
        self.page_started = false;
    }

    /// Encode one packed row into the current DATA page. Numeric raw cells are
    /// canonical f64 bytes and are re-encoded to the file's declared numeric
    /// width (including truncated numerics and special missing values).
    pub fn writeRawRow(self: *StreamWriter, raw: []const u8) !void {
        if (!self.opened or self.finished) return error.Damaged;
        // A failed flush may have advanced the private file partway.
        // Only cleanup is safe after an incomplete write.
        errdefer self.finished = true;
        if (raw.len != self.raw_row_bytes) return error.SchemaMismatch;
        if (!self.page_started) try self.startPage();
        const data_start = self.layout.phl + 8;
        const row_off = data_start + self.row_in_page * self.row_len;
        for (0..self.file_offs.len) |i| {
            const fo = row_off + self.file_offs[i];
            const fw = self.file_widths[i];
            if (self.is_num[i]) {
                const ro = self.raw_offs[i];
                const x: f64 = @bitCast(std.mem.readInt(u64, raw[ro..][0..8], .little));
                var le: [8]u8 = undefined;
                std.mem.writeInt(u64, &le, encodeNumber(x), .little);
                @memcpy(self.page_buf[fo..][0..fw], le[8 - fw ..]);
            } else {
                const ro = self.raw_offs[i];
                if (fw != self.raw_widths[i]) return error.SchemaMismatch;
                @memcpy(self.page_buf[fo..][0..fw], raw[ro..][0..fw]);
            }
        }
        self.row_in_page += 1;
        self.rows_written += 1;
        if (self.row_in_page >= self.rows_per_data_page) try self.flushPage();
    }

    fn patchU64(self: *StreamWriter, file_off: usize, value: u64) !void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, value, .little);
        try self.atomic.file.writePositionalAll(self.io, &b, file_off);
    }

    /// Flush the final partial page, patch the header/ROW_SIZE counts, sync
    /// and atomically replace the destination. Existing destinations stay
    /// untouched until this final replace.
    pub fn finish(self: *StreamWriter) !void {
        return self.commit(true);
    }

    /// New-only outputs must not replace a file that appeared during a step.
    pub fn finishNew(self: *StreamWriter) !void {
        return self.commit(false);
    }

    fn commit(self: *StreamWriter, replace: bool) !void {
        var file = try self.seal();
        defer file.deinit(self.io);
        if (replace) try file.replace(self.io) else try file.link(self.io);
    }

    /// Return ownership of the complete, unpublished file. The directory
    /// writer can now prepare its companion files before any replacement.
    pub fn seal(self: *StreamWriter) !std.Io.File.Atomic {
        if (!self.opened or self.finished) return error.Damaged;
        self.finished = true;
        if (self.row_in_page > 0) try self.flushPage();
        const page_count = 1 + self.pages_written;
        // Header page count (64-bit writer).
        var hb: [8]u8 = undefined;
        std.mem.writeInt(u64, &hb, @intCast(page_count), .little);
        try self.atomic.file.writePositionalAll(self.io, &hb, self.header_page_count_off);
        // ROW_SIZE total_row_count at +48 and +776 for the 64-bit writer.
        try self.patchU64(self.row_size_off + 48, @intCast(self.rows_written));
        try self.patchU64(self.row_size_off + 776, @intCast(self.rows_written));
        if (self.rows_written > 0) {
            // loc2 = first DATA page (page 2, block 1); loc3 = last page/rows.
            var loc: [16]u8 = undefined;
            std.mem.writeInt(u64, loc[0..8], 2, .little);
            std.mem.writeInt(u64, loc[8..16], 1, .little);
            try self.atomic.file.writePositionalAll(self.io, &loc, self.row_size_off + 544);
            std.mem.writeInt(u64, loc[0..8], @intCast(page_count), .little);
            std.mem.writeInt(u64, loc[8..16], @intCast(self.last_page_rows), .little);
            try self.atomic.file.writePositionalAll(self.io, &loc, self.row_size_off + 560);
        }
        try self.atomic.file.sync(self.io);
        self.opened = false;
        return self.atomic;
    }

    pub fn deinit(self: *StreamWriter, io: std.Io) void {
        if (self.opened) self.atomic.deinit(io);
        if (self.prefix.len > 0) self.allocator.free(self.prefix);
        self.allocator.free(self.page_buf);
        self.allocator.free(self.file_offs);
        self.allocator.free(self.file_widths);
        self.allocator.free(self.raw_offs);
        self.allocator.free(self.raw_widths);
        self.allocator.free(self.is_num);
    }
};

/// STAT-DATASET-001: the data set TYPE= from the ROW_SIZE subheader's text ref
/// (null = ordinary set). Fail loud: a ref outside the pools, or text that is
/// not a SAS name, is Damaged — a typed file must never read back as raw rows
/// (a TYPE=CORR set read as plain data feeds a Table A.1 consumer its _TYPE_
/// rows as observations). The only short ROW_SIZE accepted is the historic
/// opensas 28-byte 32-bit writer layout, whose TYPE= rides in the `.labels`
/// sidecar (compatibility only; the current writer stamps the ref).
fn readType(a: std.mem.Allocator, bytes: []const u8, soff: usize, slen: usize, type_ref: usize, texts: []const usize, u64f: bool) Error!?[]const u8 {
    if (slen < type_ref + 6) {
        if (!u64f and slen == legacy_rowsize_len) return null;
        return error.Damaged;
    }
    const idx = rd16(bytes, soff + type_ref);
    const off = rd16(bytes, soff + type_ref + 2);
    const len = rd16(bytes, soff + type_ref + 4);
    if (len == 0) return null;
    if (idx >= texts.len) return error.Damaged;
    const start = texts[idx] + off;
    if (start > bytes.len or start + len > bytes.len) return error.Damaged;
    const raw = std.mem.trim(u8, bytes[start..][0..len], " \x00");
    if (raw.len == 0) return null;
    // SAS's creator type for an ordinary DATA-step data set is DATASTEP; the
    // data set has no TYPE= attribute in that case.
    if (std.ascii.eqlIgnoreCase(raw, "DATASTEP")) return null;
    for (raw, 0..) |c, i| {
        if (!(std.ascii.isAlphabetic(c) or c == '_' or (i > 0 and std.ascii.isDigit(c)))) {
            return error.Damaged;
        }
    }
    return try std.ascii.allocUpperString(a, raw);
}

/// The data set LABEL from the ROW_SIZE subheader's text-pool ref. Unlike TYPE=,
/// a label may be arbitrary text (spaces, punctuation), so only the reference's
/// bounds are validated. The label is always copied: an encrypted read parses a
/// temporary plaintext image that the caller wipes.
fn readDatasetLabel(a: std.mem.Allocator, bytes: []const u8, soff: usize, slen: usize, label_ref: usize, texts: []const usize, u64f: bool) Error!?[]const u8 {
    if (slen < label_ref + 6) {
        if (!u64f and slen == legacy_rowsize_len) return null;
        return error.Damaged;
    }
    const idx = rd16(bytes, soff + label_ref);
    const off = rd16(bytes, soff + label_ref + 2);
    const len = rd16(bytes, soff + label_ref + 4);
    if (len == 0) return null;
    if (idx >= texts.len) return error.Damaged;
    const start = texts[idx] + off;
    if (start > bytes.len or start + len > bytes.len) return error.Damaged;
    const raw = std.mem.trimEnd(u8, bytes[start..][0..len], " \x00");
    if (raw.len == 0) return null;
    return try a.dupe(u8, raw);
}

/// The ROW_SIZE length historic opensas 32-bit writers emitted before TYPE=.
const legacy_rowsize_len: usize = 28;

fn align8(x: usize) usize {
    return std.mem.alignForward(usize, x, 8);
}
fn wr16(b: []u8, o: usize, v: usize) void {
    std.mem.writeInt(u16, b[o..][0..2], @intCast(v), .little);
}
fn wr32(b: []u8, o: usize, v: usize) void {
    std.mem.writeInt(u32, b[o..][0..4], @intCast(v), .little);
}

fn rd16(b: []const u8, o: usize) usize {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}
fn rd32(b: []const u8, o: usize) usize {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}
/// Read an unsigned little-endian field whose width follows the file's bitness:
/// 8 bytes in a u64 (0x33) file, 4 in a 32-bit (0x22) file. One branch, reused at
/// every width-varying call site — this concentration (vs an inline `if (u64f)
/// rd64 else rd32` at each site) is load-bearing: it keeps read()'s live-value
/// count low enough that Zig 0.16's self-hosted x86_64 backend register-allocates
/// it correctly. Callers guard o+8 ≤ b.len (u64) / o+4 (32-bit) before calling.
fn rdw(b: []const u8, o: usize, u64f: bool) usize {
    return if (u64f) @intCast(std.mem.readInt(u64, b[o..][0..8], .little)) else rd32(b, o);
}

/// A SAS numeric: an IEEE double stored little-endian, truncated to its `width`
/// high-order bytes (low bytes dropped). Reconstruct into the top of an 8-byte
/// buffer, low bytes zero. A NaN result is a SAS missing.
///
/// The three high bytes of a missing value are FFFF followed by the
/// complemented sort rank: 0 for ._, 1 for ., and 2 through 27 for .A to .Z.
/// Older writers also used complemented ASCII codes in the same position.
fn readNumber(field: []const u8) Value {
    var buf = [_]u8{0} ** 8;
    const w = @min(field.len, 8);
    @memcpy(buf[8 - w ..], field[0..w]);
    const x: f64 = @bitCast(std.mem.readInt(u64, &buf, .little));
    if (!std.math.isNan(x)) return .{ .num = x };
    const bits: u64 = @bitCast(x);
    if (bits >> 48 != 0xffff) return Value.missing;
    const code: u8 = ~@as(u8, @truncate(bits >> 40));
    return switch (code) {
        0 => Value.specialMissing('_'),
        2...27 => Value.specialMissing('A' + (code - 2)),
        'A'...'Z', '_' => Value.specialMissing(code), // legacy ASCII tags
        else => Value.missing, // plain dot (rank 1), legacy dot or unknown
    };
}

fn encodeNumber(x: f64) u64 {
    if (!std.math.isNan(x)) return @bitCast(x);
    const tag = ~Value.missingRank(x);
    return 0xffff_0000_0000_0000 | (@as(u64, tag) << 40);
}

test "native numeric missing codes: exact bytes, including truncated fields" {
    const t = std.testing;
    // Pin each on-disk tag independently of the decoder. All three significant
    // bytes survive even the shortest supported numeric length.
    for ("_.ABCDEFGHIJKLMNOPQRSTUVWXYZ", 0..) |c, rank| {
        const tag: u8 = 0xff - @as(u8, @intCast(rank));
        const expected = [8]u8{ 0, 0, 0, 0, 0, tag, 0xff, 0xff };
        var actual: [8]u8 = undefined;
        std.mem.writeInt(u64, &actual, encodeNumber(Value.specialMissing(c).num), .little);
        try t.expectEqualSlices(u8, &expected, &actual);
        for (3..9) |width| {
            const back = readNumber(expected[8 - width ..]);
            try t.expect(back.isMissing());
            try t.expectEqual(c, Value.missingChar(back.num));
        }
    }
    try t.expectEqual(@as(u64, @bitCast(@as(f64, 3.5))), encodeNumber(3.5));
}

test "native numeric widths: plain, AES and AES2 retain short fields and adjacent values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ds = Dataset.init(a, "work.narrow");
    const names = [_][]const u8{ "n3", "n4", "n5", "n6", "n7", "n8" };
    for (names, 3..) |name, width| {
        _ = try ds.addColumn(name, .num);
        ds.setLen(name, width);
    }
    _ = try ds.addColumn("tail", .char);
    ds.setLen("tail", 4);
    var cred = try Credential.init("DemoKey42");
    defer cred.deinit();
    for (0..2) |pass| {
        if (pass == 1) {
            for ("_.ABCDEFGHIJKLMNOPQRSTUVWXYZ") |c| {
                const missing = Value.specialMissing(c);
                try ds.appendRow(&.{ missing, missing, missing, missing, missing, missing, .{ .str = "tail" } });
            }
            const pi = Value{ .num = std.math.pi };
            try ds.appendRow(&.{ pi, pi, pi, pi, pi, pi, .{ .str = "end" } });
        }
        for ([_]Encryption{ .none, .aes, .aes2 }) |mode| {
            const bytes = try writeWithOptions(a, &ds, .{ .encryption = mode, .credential = &cred });
            const back = try readWithOptions(a, bytes, "work.back", .{ .credential = &cred });
            try t.expectEqual(ds.rowCount(), back.rowCount());
            for (names, 0..) |name, i| {
                try t.expectEqualStrings(name, back.columns.items[i].name);
                try t.expectEqual(i + 3, back.columns.items[i].len orelse 8);
            }
            if (pass == 0) continue;
            for ("_.ABCDEFGHIJKLMNOPQRSTUVWXYZ", 0..) |c, r| {
                for (back.row(r)[0..6]) |v| {
                    try t.expect(v.isMissing());
                    try t.expectEqual(c, Value.missingChar(v.num));
                }
                try t.expectEqualStrings("tail", back.row(r)[6].str);
            }
            // Dropping precision keeps the high bytes, without rounding.
            const last = back.row(back.rowCount() - 1);
            for (last[0..6], 3..) |v, width| {
                const mask = @as(u64, 0xffffffffffffffff) << @intCast((8 - width) * 8);
                try t.expectEqual(@as(u64, 0x400921fb54442d18) & mask, @as(u64, @bitCast(v.num)));
            }
            try t.expectEqualStrings("end", last[6].str);
        }
    }
}

test "readNumber: full, truncated, and missing" {
    const t = std.testing;
    // 1.0 = 0x3FF0000000000000 → LE bytes 00 00 00 00 00 00 f0 3f
    try t.expectEqual(@as(f64, 1), readNumber(&.{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xf0, 0x3f }).num);
    // 991.0 (DDDY, dd.sas7bdat row 0), byte-exact from the file
    try t.expectEqual(@as(f64, 991), readNumber(&.{ 0x00, 0x00, 0x00, 0x00, 0x00, 0xf8, 0x8e, 0x40 }).num);
    // 1.0 truncated to 3 high bytes (00 f0 3f) rehydrates to 1.0
    try t.expectEqual(@as(f64, 1), readNumber(&.{ 0x00, 0xf0, 0x3f }).num);
    // a quiet NaN is a SAS missing
    try t.expect(readNumber(&.{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xf8, 0x7f }).isMissing());
    // Legacy missing tags: BE ffff<tag>… , tag = ~ascii → .A/.Z/._ ; plain . (0xD1)
    try t.expectEqual(@as(u8, 'A'), Value.missingChar(readNumber(&.{ 0, 0, 0, 0, 0, 0xbe, 0xff, 0xff }).num));
    try t.expectEqual(@as(u8, 'Z'), Value.missingChar(readNumber(&.{ 0, 0, 0, 0, 0, 0xa5, 0xff, 0xff }).num));
    try t.expectEqual(@as(u8, '_'), Value.missingChar(readNumber(&.{ 0, 0, 0, 0, 0, 0xa0, 0xff, 0xff }).num));
    try t.expectEqual(@as(u8, '.'), Value.missingChar(readNumber(&.{ 0, 0, 0, 0, 0, 0xd1, 0xff, 0xff }).num));
    try t.expect(readNumber(&.{ 0, 0, 0, 0, 0, 0xd1, 0xff, 0xff }).isMissing());
}

test "read tagged_na.sas7bdat: numeric special missing .A/.H/.Z (GH#54)" {
    // A REAL SAS-authored file (haven test data): one numeric col x = 1 2 3 4 5 .A .H .Z.
    // Oracle (pyreadstat, user_missing=True): [1,2,3,4,5,'A','H','Z']. Asserts on the
    // decoded VALUE (present number / special-missing letter), not formatted output —
    // the column carries a user format XFMT absent from any catalog, irrelevant here.
    const t = std.testing;
    const bytes = @embedFile("testdata/tagged_na.sas7bdat");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ds = try read(arena.allocator(), bytes, "work.tn");

    try t.expectEqual(@as(usize, 1), ds.columns.items.len);
    try t.expectEqualStrings("x", ds.columns.items[0].name);
    try t.expectEqual(@as(usize, 8), ds.rowCount());
    // rows 0..4: present 1..5
    for (0..5) |i| try t.expectEqual(@as(f64, @floatFromInt(i + 1)), ds.row(i)[0].num);
    // rows 5..7: special missing .A .H .Z (NaN != NaN → compare via missingChar)
    try t.expect(ds.row(5)[0].isMissing() and ds.row(6)[0].isMissing() and ds.row(7)[0].isMissing());
    try t.expectEqual(@as(u8, 'A'), Value.missingChar(ds.row(5)[0].num));
    try t.expectEqual(@as(u8, 'H'), Value.missingChar(ds.row(6)[0].num));
    try t.expectEqual(@as(u8, 'Z'), Value.missingChar(ds.row(7)[0].num));
}

test "multi-page: rows accumulate across separate DATA pages (E-sas7read)" {
    try checkMultiPage32(0x00, 196);
}

test "32-bit page pointers with four-byte header alignment (GH#109)" {
    try checkMultiPage32(0x33, 200);
}

fn checkMultiPage32(alignment: u8, header_off: usize) !void {
    // Real CDISC domains spread rows over hundreds of DATA pages; but
    // every committed real file keeps its rows on page 0, so craft a minimal file with
    // one numeric column, a schema-only MIX page, then two DATA pages holding one
    // row each — proving the page walk reads rows from BOTH data pages, not just the
    // first. (Real multi-hundred-page files are verified out of tree.)
    const t = std.testing;
    const hlen = 512;
    const psize = 512;
    var buf = [_]u8{0} ** (hlen + 3 * psize);
    @memcpy(buf[0..32], &magic);
    buf[32] = 0x22; // 32-bit
    buf[35] = alignment;
    buf[37] = 0x01; // little-endian
    std.mem.writeInt(u32, buf[header_off..][0..4], hlen, .little);
    std.mem.writeInt(u32, buf[header_off + 4 ..][0..4], psize, .little);
    std.mem.writeInt(u32, buf[header_off + 8 ..][0..4], 3, .little); // page_count

    // page 0: MIX carrying ROW_SIZE + COL_ATTR subheaders and zero rows.
    const p0 = hlen;
    std.mem.writeInt(u16, buf[p0 + 16 ..][0..2], page_mix, .little);
    std.mem.writeInt(u16, buf[p0 + 18 ..][0..2], 2, .little); // block == nsub → 0 rows
    std.mem.writeInt(u16, buf[p0 + 20 ..][0..2], 2, .little); // nsub
    const sp = p0 + 24; // subheader-pointer array
    std.mem.writeInt(u32, buf[sp..][0..4], 48, .little); // ROW_SIZE @ +48
    // 28 = the historic opensas 32-bit writer ROW_SIZE (no TYPE= ref; kept for
    // compatibility with older opensas files; STAT-DATASET-001)
    std.mem.writeInt(u32, buf[sp + 4 ..][0..4], 28, .little);
    std.mem.writeInt(u32, buf[sp + 12 ..][0..4], 80, .little); // COL_ATTR @ +80
    std.mem.writeInt(u32, buf[sp + 16 ..][0..4], 24, .little);
    std.mem.writeInt(u32, buf[p0 + 48 ..][0..4], sig_row_size, .little);
    std.mem.writeInt(u32, buf[p0 + 48 + 20 ..][0..4], 8, .little); // row_len
    std.mem.writeInt(u32, buf[p0 + 48 + 24 ..][0..4], 2, .little); // row_count
    std.mem.writeInt(u32, buf[p0 + 80 ..][0..4], sig_col_attr, .little);
    std.mem.writeInt(u32, buf[p0 + 80 + 12 ..][0..4], 0, .little); // col offset
    std.mem.writeInt(u32, buf[p0 + 80 + 16 ..][0..4], 8, .little); // col width
    buf[p0 + 80 + 12 + 10] = 1; // type byte: 1 = numeric (2 would be char)

    // pages 1 and 2: one DATA row each (42.0, then 99.0).
    const p1 = hlen + psize;
    std.mem.writeInt(u16, buf[p1 + 16 ..][0..2], page_data, .little);
    std.mem.writeInt(u16, buf[p1 + 18 ..][0..2], 1, .little);
    std.mem.writeInt(u64, buf[p1 + 24 ..][0..8], @bitCast(@as(f64, 42)), .little);
    const p2 = hlen + 2 * psize;
    std.mem.writeInt(u16, buf[p2 + 16 ..][0..2], page_data, .little);
    std.mem.writeInt(u16, buf[p2 + 18 ..][0..2], 1, .little);
    std.mem.writeInt(u64, buf[p2 + 24 ..][0..8], @bitCast(@as(f64, 99)), .little);

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ds = try read(arena.allocator(), &buf, "work.mp");
    try t.expectEqual(@as(usize, 1), ds.columns.items.len);
    try t.expectEqual(@as(usize, 2), ds.rowCount());
    try t.expectEqual(@as(f64, 42), ds.row(0)[0].num); // page 1
    try t.expectEqual(@as(f64, 99), ds.row(1)[0].num); // page 2 — the multi-page proof
}

test "reader attaches a COLUMN_FORMAT name (GH#30)" {
    // Hand-craft a minimal 32-bit LE file whose schema page carries a
    // COLUMN_FORMAT subheader at the real readstat offsets (format text-pool ref
    // @+34/+36/+38, label @+40/+42/+44), proving the reader parses the attached
    // format independently of the current 64-bit writer, which also emits
    // standard COLUMN_FORMAT subheaders.
    const t = std.testing;
    const hlen = 512;
    const psize = 512;
    var buf = [_]u8{0} ** (hlen + psize);
    @memcpy(buf[0..32], &magic);
    buf[32] = 0x22; // 32-bit
    buf[35] = 0x00; // a1 = 0
    buf[37] = 0x01; // little-endian
    std.mem.writeInt(u32, buf[196..][0..4], hlen, .little);
    std.mem.writeInt(u32, buf[200..][0..4], psize, .little);
    std.mem.writeInt(u32, buf[204..][0..4], 1, .little); // page_count

    // page 0: MIX, 5 subheaders, zero rows (block == nsub).
    const p0 = hlen;
    std.mem.writeInt(u16, buf[p0 + 16 ..][0..2], page_mix, .little);
    std.mem.writeInt(u16, buf[p0 + 18 ..][0..2], 5, .little);
    std.mem.writeInt(u16, buf[p0 + 20 ..][0..2], 5, .little);
    const sp = p0 + 24;
    const subs = [_][2]u32{ // (offset-in-page, length)
        .{ 112, 28 }, // ROW_SIZE
        .{ 88, 24 }, // COL_TEXT
        .{ 140, 20 }, // COL_NAME
        .{ 160, 24 }, // COL_ATTR
        .{ 184, 52 }, // COL_FORMAT
    };
    for (subs, 0..) |s, i| {
        std.mem.writeInt(u32, buf[sp + i * sp_len ..][0..4], s[0], .little);
        std.mem.writeInt(u32, buf[sp + i * sp_len + 4 ..][0..4], s[1], .little);
    }
    // COL_TEXT pool (base = subheader + 4): "X" (name), "BEST12." (format),
    // "In File X" (label).
    std.mem.writeInt(u32, buf[p0 + 88 ..][0..4], sig_col_text, .little);
    @memcpy(buf[p0 + 92 ..][0..17], "XBEST12.In File X");
    // ROW_SIZE: row_len@+20, row_count@+24 (both irrelevant here → 8, 0).
    std.mem.writeInt(u32, buf[p0 + 112 ..][0..4], sig_row_size, .little);
    std.mem.writeInt(u32, buf[p0 + 112 + 20 ..][0..4], 8, .little);
    // COL_NAME: one entry (text 0, off 0, len 1 → "X").
    std.mem.writeInt(u32, buf[p0 + 140 ..][0..4], sig_col_name, .little);
    std.mem.writeInt(u16, buf[p0 + 140 + 12 + 4 ..][0..2], 1, .little); // len
    // COL_ATTR: one numeric column (off 0, width 8, type 1).
    std.mem.writeInt(u32, buf[p0 + 160 ..][0..4], sig_col_attr, .little);
    std.mem.writeInt(u32, buf[p0 + 160 + 12 + 4 ..][0..4], 8, .little); // width
    buf[p0 + 160 + 12 + 10] = 1; // numeric
    // COL_FORMAT: format ref index@+34=0, offset@+36=1, length@+38=7 → "BEST12.";
    // label ref index@+40=0 (zero-filled), offset@+42=8, length@+44=9 → "In File X".
    std.mem.writeInt(u32, buf[p0 + 184 ..][0..4], sig_col_format, .little);
    std.mem.writeInt(u16, buf[p0 + 184 + 36 ..][0..2], 1, .little); // pool offset
    std.mem.writeInt(u16, buf[p0 + 184 + 38 ..][0..2], 7, .little); // length
    std.mem.writeInt(u16, buf[p0 + 184 + 42 ..][0..2], 8, .little); // label pool offset
    std.mem.writeInt(u16, buf[p0 + 184 + 44 ..][0..2], 9, .little); // label length

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ds = try read(arena.allocator(), &buf, "work.f");
    try t.expectEqual(@as(usize, 1), ds.columns.items.len);
    try t.expectEqualStrings("X", ds.columns.items[0].name);
    try t.expect(ds.columns.items[0].format != null);
    try t.expectEqualStrings("BEST12.", ds.columns.items[0].format.?);
    try t.expectEqualStrings("In File X", ds.columns.items[0].label.?);
}

test "read hadley.sas7bdat: real-file COLUMN_FORMAT names (GH#31, non-circular)" {
    // A REAL, externally-authored 32-bit SAS file (tidyverse/haven test data). It
    // cannot share a wrong offset assumption with the reader — that is the whole
    // point vs the hand-built GH#30 self-test. pyreadstat's oracle:
    //   original_variable_types = {id:None, workshop:'WORKSHOP', gender:'$GENDER',
    //                              q1..q4: None}
    const t = std.testing;
    const bytes = @embedFile("testdata/hadley.sas7bdat");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ds = try read(arena.allocator(), bytes, "work.hadley");

    const want_names = [_][]const u8{ "id", "workshop", "gender", "q1", "q2", "q3", "q4" };
    try t.expectEqual(want_names.len, ds.columns.items.len);
    for (want_names, 0..) |n, i| try t.expectEqualStrings(n, ds.columns.items[i].name);

    // workshop → WORKSHOP, gender → $GENDER, everything else no format.
    try t.expectEqualStrings("WORKSHOP", ds.columns.items[1].format.?);
    try t.expectEqualStrings("$GENDER", ds.columns.items[2].format.?);
    for ([_]usize{ 0, 3, 4, 5, 6 }) |i| try t.expect(ds.columns.items[i].format == null);
}

test "real files carry variable LABELS in-file: hadley q1–q4 (GAP-sas7bdatlabelsubheader, non-circular)" {
    // The other half of GH#31's evidence class: a REAL, externally-authored 32-bit
    // SAS file whose COLUMN_FORMAT subheaders carry LABEL text-pool refs (the
    // triple at fmt_ref+6). It cannot share a wrong offset assumption with the
    // reader. hadley.sas7bdat labels the four survey questions and nothing else.
    // The u64 label offsets (fmt_ref+6 = +52/+54/+56) compose two verified deltas
    // (u64 widening via test7's formats, the fmt→label +6 via this 32-bit file):
    // no committed real u64 file carries labels.
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const hadley = try read(a, @embedFile("testdata/hadley.sas7bdat"), "work.hadley");
    for ([_]usize{ 0, 1, 2 }) |i| try t.expect(hadley.columns.items[i].label == null);
    const q_labels = [_][]const u8{
        "The instructor was well prepared",
        "The instructor communicated well",
        "The course material was helpful",
        "Overall, I found the workhsop useful", // [sic] — the file's own spelling
    };
    for (q_labels, 3..) |l, i| try t.expectEqualStrings(l, hadley.columns.items[i].label.?);

    // No label anywhere in the u64 test7 file → every label ref decodes empty.
    const t7 = try read(a, @embedFile("testdata/test7.sas7bdat"), "work.t7");
    for (t7.columns.items) |c| try t.expect(c.label == null);
}

test "write → read round-trips a mixed num/char dataset incl. missing (E-sas7write)" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var src = Dataset.init(a, "work.out");
    _ = try src.addColumn("ID", .num);
    _ = try src.addColumn("NAME", .char);
    _ = try src.addColumn("AMT", .num);
    try src.appendRow(&.{ .{ .num = 1 }, .{ .str = "Alice" }, .{ .num = 100.5 } });
    try src.appendRow(&.{ .{ .num = 2 }, .{ .str = "Bo" }, Value.missing }); // missing numeric
    try src.appendRow(&.{ .{ .num = 3 }, .{ .str = "Charlie" }, .{ .num = -7 } });

    const bytes = try write(a, &src);
    const back = try read(a, bytes, "work.rt");

    try t.expectEqual(@as(usize, 3), back.columns.items.len);
    try t.expectEqualStrings("ID", back.columns.items[0].name);
    try t.expectEqualStrings("NAME", back.columns.items[1].name);
    try t.expectEqualStrings("AMT", back.columns.items[2].name);
    try t.expect(back.columns.items[0].type == .num);
    try t.expect(back.columns.items[1].type == .char);

    try t.expectEqual(@as(usize, 3), back.rowCount());
    try t.expectEqual(@as(f64, 1), back.row(0)[0].num);
    try t.expectEqualStrings("Alice", back.row(0)[1].str);
    try t.expectEqual(@as(f64, 100.5), back.row(0)[2].num);
    try t.expectEqualStrings("Bo", back.row(1)[1].str);
    try t.expect(back.row(1)[2].isMissing()); // missing survived
    try t.expectEqual(@as(f64, 3), back.row(2)[0].num);
    try t.expectEqualStrings("Charlie", back.row(2)[1].str);
    try t.expectEqual(@as(f64, -7), back.row(2)[2].num);
}

test "write → read preserves a char column's DECLARED length over the data max (BUG-libnamelenloss)" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `length code $8; code='AB';` — declared 8, widest value 2. The writer
    // stores 8 as the COLUMN_ATTR width; the reader must restore it as
    // Column.len, not shrink to the data max 2 (SDTM controlled metadata).
    var src = Dataset.init(a, "work.d");
    _ = try src.addColumn("code", .char);
    src.setLen("code", 8);
    try src.appendRow(&.{.{ .str = "AB" }});
    try src.appendRow(&.{.{ .str = "CD" }});

    const back = try read(a, try write(a, &src), "work.rt");
    try t.expectEqual(@as(?usize, 8), back.columns.items[0].len);
    try t.expectEqualStrings("AB", back.row(0)[0].str);
}

test "write → read: multi-page rows (more than one DATA page) (E-sas7write)" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var src = Dataset.init(a, "work.big");
    _ = try src.addColumn("V", .num);
    // 2000 rows × 8 bytes = 16000B > one 4096B page's row area → forces >1 DATA page
    for (0..2000) |i| try src.appendRow(&.{.{ .num = @floatFromInt(i) }});

    const back = try read(a, try write(a, &src), "work.rt");
    try t.expectEqual(@as(usize, 2000), back.rowCount());
    try t.expectEqual(@as(f64, 0), back.row(0)[0].num);
    try t.expectEqual(@as(f64, 1999), back.row(1999)[0].num);
}

test "write → read: special missing .A/.Z/._ survive the round-trip (SAS7BDAT-writespecialmissing)" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var src = Dataset.init(a, "work.sm");
    _ = try src.addColumn("V", .num);
    try src.appendRow(&.{.{ .num = 42 }}); // present number, control
    try src.appendRow(&.{Value.specialMissing('A')});
    try src.appendRow(&.{Value.specialMissing('Z')});
    try src.appendRow(&.{Value.specialMissing('_')});
    try src.appendRow(&.{Value.missing}); // plain missing

    const back = try read(a, try write(a, &src), "work.rt");
    try t.expectEqual(@as(usize, 5), back.rowCount());
    try t.expectEqual(@as(f64, 42), back.row(0)[0].num);
    try t.expectEqual(@as(u8, 'A'), Value.missingChar(back.row(1)[0].num));
    try t.expectEqual(@as(u8, 'Z'), Value.missingChar(back.row(2)[0].num));
    try t.expectEqual(@as(u8, '_'), Value.missingChar(back.row(3)[0].num));
    try t.expect(back.row(4)[0].isMissing());
    try t.expectEqual(@as(u8, '.'), Value.missingChar(back.row(4)[0].num));
}

test "truncated file fails loud: read rows < declared row_count → Damaged (BUG-sas7bdattruncread)" {
    // The clinical worst case: a sas7bdat truncated on disk used to return a
    // SILENTLY-PARTIAL dataset, no error. Now: error.Damaged.
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var src = Dataset.init(a, "work.t");
    _ = try src.addColumn("V", .num);
    for (0..2000) |i| try src.appendRow(&.{.{ .num = @floatFromInt(i) }});
    const bytes = try write(a, &src);

    // Control: the COMPLETE file still reads all 2000 declared rows.
    const full = try read(a, bytes, "work.rt");
    try t.expectEqual(@as(usize, 2000), full.rowCount());
    try t.expectEqual(@as(f64, 1999), full.row(1999)[0].num);

    // Cut mid-data: the MIX metadata page is intact (it holds the schema and
    // the first rows); the first DATA page is cut after 50 rows. The row walk
    // runs out of bytes — Damaged, not a silently truncated dataset.
    const a1: usize = if (bytes[35] == 0x33) 4 else 0;
    const hlen = rd32(bytes, 196 + a1);
    const psize = rd32(bytes, 200 + a1);
    const page_hdr: usize = if (bytes[32] == 0x33) 40 else 24;
    const mid_data = hlen + psize + page_hdr + 50 * 8;
    try t.expectError(error.Damaged, read(a, bytes[0..mid_data], "work.rt"));

    // Data page entirely absent (schema intact, declares the full row count,
    // EOF after the MIX page).
    try t.expectError(error.Damaged, read(a, bytes[0 .. hlen + psize], "work.rt"));

    // Schema itself damaged (ROW_SIZE subheader unparseable → row_len 0) with
    // columns present: also loud, never a silently-empty dataset. (Pure
    // truncation can't reach this branch — our writer lays ROW_SIZE below
    // COL_ATTR — so clobber the signature instead; same sweep-skip shape.)
    const mut = try a.dupe(u8, bytes);
    const sig_at = std.mem.indexOf(u8, mut, &[_]u8{ 0xF7, 0xF7, 0xF7, 0xF7 }).?;
    @memset(mut[sig_at..][0..4], 0);
    try t.expectError(error.Damaged, read(a, mut, "work.rt"));

    // No false alarm: a valid EMPTY dataset (0 declared, 0 read) still reads.
    var empty = Dataset.init(a, "work.e");
    _ = try empty.addColumn("V", .num);
    const eds = try read(a, try write(a, &empty), "work.re");
    try t.expectEqual(@as(usize, 0), eds.rowCount());
}

test "rejects non-sas7bdat and big-endian" {
    const t = std.testing;
    try t.expectError(error.NotSas7bdat, read(t.allocator, "not a sas file at all!!", "x"));
    // big-endian (byte 37 != 0x01) is unsupported on both bitnesses.
    var hdr = [_]u8{0} ** 288;
    @memcpy(hdr[0..32], &magic);
    hdr[37] = 0x00; // big-endian marker
    try t.expectError(error.Unsupported, read(t.allocator, &hdr, "x"));
}

test "read test7.sas7bdat: real 64-bit (u64) file (SAS7BDAT-u64, non-circular vs pyreadstat)" {
    // A REAL 64-bit sas7bdat (byte 32 == 0x33) from pandas' public test suite
    // (BSD-licensed). Oracle = pyreadstat: 10 rows × 100 cols, Column1..Column100;
    // Column1 numeric, Column2 $9 char, Column4 MMDDYY10 date. Values below are
    // pyreadstat's, so wrong u64 offsets cannot silently pass (the #31/#34 lesson).
    // Exercises the u64 page/subheader/attr/name/format layout end to end. This is
    // ALSO the arch guard: the reader miscompiled the 32-bit fixtures on the
    // self-hosted x86_64 backend before rdw() concentrated the width branch — the
    // corpus runs on aarch64 and CI on x86_64, so both must stay green.
    const t = std.testing;
    const bytes = @embedFile("testdata/test7.sas7bdat");
    try t.expectEqual(@as(u8, 0x33), bytes[32]); // this IS a 64-bit file
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const ds = try read(arena.allocator(), bytes, "work.t7");

    try t.expectEqual(@as(usize, 100), ds.columns.items.len);
    try t.expectEqual(@as(usize, 10), ds.rowCount());
    try t.expectEqualStrings("Column1", ds.columns.items[0].name);
    try t.expectEqualStrings("Column2", ds.columns.items[1].name);
    try t.expectEqualStrings("Column100", ds.columns.items[99].name);
    try t.expect(ds.columns.items[0].type == .num);
    try t.expect(ds.columns.items[1].type == .char);
    try t.expect(ds.columns.items[3].type == .num); // MMDDYY10 date is numeric

    // row 0: Column1=0.636, Column2="pear", Column3=84, Column4=2170, Column6="apple"
    try t.expectEqual(@as(f64, 0.636), ds.row(0)[0].num);
    try t.expectEqualStrings("pear", ds.row(0)[1].str);
    try t.expectEqual(@as(f64, 84), ds.row(0)[2].num);
    try t.expectEqual(@as(f64, 2170), ds.row(0)[3].num);
    try t.expectEqualStrings("apple", ds.row(0)[5].str);
    // row 1: Column1=0.283, Column2="dog"
    try t.expectEqual(@as(f64, 0.283), ds.row(1)[0].num);
    try t.expectEqualStrings("dog", ds.row(1)[1].str);

    // Attached FORMAT parses off the u64 COLUMN_FORMAT layout (GH#30/#31/#34) and
    // the width/decimal fields are read too: "MMDDYY10." is preserved. On plain
    // files the sibling .labels sidecar can still override this base layer.
    try t.expectEqualStrings("MMDDYY10.", ds.columns.items[3].format.?);
}

// STAT-DATASET-001 (d): data set TYPE= in the sas7bdat ROW_SIZE subheader.
// The four files were written by SAS 9.4 (u64 Linux, BUFSIZE=8192) from invented
// data and copied byte-for-byte: no TYPE=, TYPE=CORR (+ data set label, rows
// MEAN STD N CORR CORR), a user type MYTYP, and TYPE=COV with 300 rows over
// MIX + 4 DATA pages. Non-circular: the writer cannot share a wrong offset.
test "STAT-DATASET-001: SAS-written sas7bdat files carry TYPE= in ROW_SIZE" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try read(a, @embedFile("testdata/stat_dataset001_plain.sas7bdat"), "work.p");
    try t.expect(plain.ds_type == null);
    try t.expect(plain.label == null);
    try t.expectEqual(@as(usize, 2), plain.rowCount());
    const corr = try read(a, @embedFile("testdata/stat_dataset001_corr.sas7bdat"), "work.c");
    try t.expectEqualStrings("CORR", corr.ds_type.?);
    try t.expectEqualStrings("Invented corr", corr.label.?);
    try t.expectEqual(@as(usize, 5), corr.rowCount());
    try t.expectEqualStrings("CORR", corr.row(3)[0].str);
    const my = try read(a, @embedFile("testdata/stat_dataset001_mytyp.sas7bdat"), "work.m");
    try t.expectEqualStrings("MYTYP", my.ds_type.?);
    const cov = try read(a, @embedFile("testdata/stat_dataset001_cov_multipage.sas7bdat"), "work.v");
    try t.expectEqualStrings("COV", cov.ds_type.?);
    try t.expect(cov.label == null);
    try t.expectEqual(@as(usize, 300), cov.rowCount());
    // The 32-bit offset (+356) on real 32-bit SAS files: blank type = ordinary.
    try t.expect((try read(a, @embedFile("testdata/hadley.sas7bdat"), "work.h")).ds_type == null);
    try t.expect((try read(a, @embedFile("testdata/tagged_na.sas7bdat"), "work.n")).ds_type == null);
    try t.expect((try read(a, @embedFile("testdata/test7.sas7bdat"), "work.t7")).ds_type == null);
}

test "STAT-DATASET-001: an undeterminable TYPE= fails loud (Damaged), never reads as raw" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = @embedFile("testdata/stat_dataset001_corr.sas7bdat");
    const pool_type = std.mem.indexOf(u8, src, "CORR    DATASTEP").?;
    // (1) type text that is not a SAS name
    const bad_txt = try a.dupe(u8, src);
    @memcpy(bad_txt[pool_type..][0..4], "C-RR");
    try t.expectError(error.Damaged, read(a, bad_txt, "work.b"));
    // (2) type ref naming a text pool that does not exist: the ROW_SIZE ref
    // (0, 20, 8) is the only such triple in the file.
    const ref = std.mem.indexOf(u8, src, &[_]u8{ 0, 0, 20, 0, 8, 0 }).?;
    const bad_idx = try a.dupe(u8, src);
    bad_idx[ref] = 7;
    try t.expectError(error.Damaged, read(a, bad_idx, "work.b"));
}

test "STAT-DATASET-001: write -> read round-trips TYPE= in-file (no sidecar)" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ds = Dataset.init(a, "work.w");
    _ = try ds.addColumn("_TYPE_", .char);
    _ = try ds.addColumn("x", .num);
    const r = try a.alloc(Value, 2);
    r[0] = .{ .str = "CORR" };
    r[1] = .{ .num = 1 };
    try ds.rows.append(a, r);
    ds.ds_type = "CORR";
    const typed = try read(a, try write(a, &ds), "work.w");
    try t.expectEqualStrings("CORR", typed.ds_type.?);
    try t.expectEqualStrings("CORR", typed.row(0)[0].str);
    ds.ds_type = null;
    try t.expect((try read(a, try write(a, &ds), "work.w")).ds_type == null);
}

test "STAT-DATASET-004: TYPE=COV / CSSCP / DISTANCE survive write -> read in-file" {
    // S154 p.10888-10889: the member type is what makes these rows a matrix;
    // "DISTANCE" fills the whole 8-byte TYPE= field.
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ds = Dataset.init(a, "work.w");
    _ = try ds.addColumn("a", .num);
    _ = try ds.addColumn("b", .num);
    const r = try a.alloc(Value, 2);
    r[0] = .{ .num = 0 };
    r[1] = .{ .num = 3 };
    try ds.rows.append(a, r);
    for ([_][]const u8{ "COV", "CSSCP", "DISTANCE" }) |ty| {
        ds.ds_type = ty;
        const back = try read(a, try write(a, &ds), "work.w");
        try t.expectEqualStrings(ty, back.ds_type.?);
        try t.expectEqual(@as(f64, 3), back.row(0)[1].num);
    }
}

fn makeLayoutDataset(a: std.mem.Allocator, name: []const u8, nrows: usize, txt_len: usize) !*Dataset {
    const ds = try a.create(Dataset);
    ds.* = Dataset.init(a, name);
    _ = try ds.addColumn("id", .num);
    _ = try ds.addColumn("txt", .char);
    ds.setLen("txt", txt_len);
    for (0..nrows) |i| {
        var vals = [_]Value{ .{ .num = @floatFromInt(i) }, .{ .str = "row" } };
        try ds.appendRow(&vals);
    }
    ds.setFormat("id", "COMMA");
    ds.setLabel("id", "Identifier");
    ds.setFormat("txt", "$CHAR");
    ds.setLabel("txt", "Text");
    ds.crdate = 2113284372.75;
    ds.modate = 2113284372.75;
    return ds;
}

fn expectSameDataset(a: *const Dataset, b: *const Dataset) !void {
    const t = std.testing;
    if (a.label) |la| {
        try t.expect(b.label != null);
        try t.expectEqualStrings(la, b.label.?);
    } else try t.expect(b.label == null);
    try t.expectEqual(a.columns.items.len, b.columns.items.len);
    for (a.columns.items, b.columns.items) |ca, cb| {
        try t.expectEqualStrings(ca.name, cb.name);
        try t.expectEqual(ca.type, cb.type);
        if (ca.format) |fa| {
            try t.expect(cb.format != null);
            try t.expectEqualStrings(fa, cb.format.?);
        } else try t.expect(cb.format == null);
        if (ca.informat) |fa| {
            try t.expect(cb.informat != null);
            try t.expectEqualStrings(fa, cb.informat.?);
        } else try t.expect(cb.informat == null);
        if (ca.label) |la| {
            try t.expect(cb.label != null);
            try t.expectEqualStrings(la, cb.label.?);
        } else try t.expect(cb.label == null);
    }
    try t.expectEqual(a.rowCount(), b.rowCount());
    for (0..a.rowCount()) |r| {
        for (0..a.columns.items.len) |c| {
            const av = a.rows.items[r][c];
            const bv = b.rows.items[r][c];
            switch (av) {
                .str => |s| {
                    try t.expect(bv == .str);
                    try t.expectEqualStrings(s, bv.str);
                },
                .num => |x| {
                    try t.expect(bv == .num);
                    if (std.math.isNan(x)) {
                        try t.expect(bv.isMissing());
                        try t.expectEqual(Value.missingChar(x), Value.missingChar(bv.num));
                    } else {
                        try t.expectEqual(@as(u64, @bitCast(x)), @as(u64, @bitCast(bv.num)));
                    }
                },
            }
        }
    }
    if (a.ds_type) |ty| {
        try t.expect(b.ds_type != null);
        try t.expectEqualStrings(ty, b.ds_type.?);
    } else try t.expect(b.ds_type == null);
}

test "writer emits 64-bit MIX metadata layout with standard subheaders" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ds = try makeLayoutDataset(a, "work.layout", 2, 100);
    ds.setFormat("id", "COMMA12.2");
    const bytes = try write(a, ds);

    const hlen = rd32(bytes, 200);
    const psize = rd32(bytes, 204);
    try t.expectEqual(@as(usize, 8192), hlen);
    try t.expectEqual(hlen, psize);
    try t.expectEqual(@as(usize, 1), rdw(bytes, 208, true));
    try t.expectEqual(@as(u8, 0x33), bytes[32]);
    try t.expectEqual(@as(u8, 0x33), bytes[35]);

    // Measured from stat_dataset001_plain.sas7bdat, written by real SAS 9.4M9
    // on 64-bit Linux. A round trip through our reader misses changes here.
    // Changing these expectations requires a fresh real-SAS run. Never update
    // them just to match the writer.
    const expected_platform = [_]u8{
        0x33, 0x22, 0x00, 0x33, 0x33, 0x01, 0x02, 0x31,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x14,
        0x00, 0x00, 0x03, 0x01, 0x18, 0x1f, 0x10, 0x11,
        0x33, 0x22, 0x00, 0x33, 0x33, 0x01, 0x02, 0x31,
        0x01, 0x33, 0x01, 0x23, 0x33, 0x00, 0x14, 0x14,
        0x00, 0x20, 0x03, 0x01, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    try t.expectEqualSlices(u8, &expected_platform, bytes[0x20..0x54]);
    try t.expectEqualStrings("SAS FILE", bytes[0x54..0x5c]);
    try t.expectEqualStrings("9.0401M9", bytes[0xe0..0xe8]);
    try t.expectEqualStrings("Linux\x00\x00\x00", bytes[0xe8..0xf0]);

    const page = bytes[hlen..][0..psize];
    const mask = rd32(bytes, 0x148);
    try t.expectEqual(mask ^ 1, rd32(page, 0));
    try t.expectEqual(@as(usize, 0x0200), rd16(page, 32));
    const nsub = rd16(page, 36);
    try t.expectEqual(@as(usize, 10), nsub);
    try t.expectEqual(nsub + 2, rd16(page, 34));
    try t.expect(rdw(page, 24, true) > 0);

    const expected_sigs = [_]u32{
        sig_row_size, sig_col_size, 0xFFFFFC00, sig_col_text, sig_col_name,
        sig_col_attr, sig_col_list, sig_col_format, sig_col_format,
    };
    var lens: [9]usize = undefined;
    for (expected_sigs, 0..) |want, i| {
        const off = rdw(page, 40 + i * 24, true);
        lens[i] = rdw(page, 48 + i * 24, true);
        try t.expectEqual(@as(u32, want), @as(u32, @intCast(rd32(page, off))));
        try t.expect(lens[i] > 0);
    }
    const term = rdw(page, 40 + 9 * 24, true);
    try t.expectEqual(@as(usize, 0), rdw(page, 48 + 9 * 24, true));
    try t.expectEqual(@as(u8, 1), page[40 + 9 * 24 + 16]);
    try t.expect(term > 0);

    // ROW_SIZE fields, locations and text references.
    const rs = rdw(page, 40, true);
    try t.expectEqual(@as(usize, 0xF0), rdw(page, rs + 8, true));
    try t.expectEqual(nsub + 2, rdw(page, rs + 16, true));
    try t.expectEqual(@as(usize, 0x223011), rdw(page, rs + 32, true));
    try t.expectEqual(psize, rdw(page, rs + 104, true));
    try t.expectEqual(mask ^ 1, rd32(page, rs + 440));
    try t.expectEqual(@as(usize, 1), rdw(page, rs + 512, true));
    try t.expectEqual(@as(usize, 2), rdw(page, rs + 520, true));
    try t.expectEqual(@as(usize, 1), rdw(page, rs + 528, true));
    try t.expectEqual(@as(usize, 9), rdw(page, rs + 536, true));
    try t.expectEqual(@as(usize, 1), rdw(page, rs + 544, true));
    try t.expectEqual(@as(usize, 11), rdw(page, rs + 552, true));
    try t.expectEqual(@as(usize, 1), rdw(page, rs + 560, true));
    try t.expectEqual(@as(usize, 12), rdw(page, rs + 568, true));
    try t.expectEqual(@as(usize, 1), rdw(page, rs + 576, true));
    try t.expectEqual(@as(usize, 8), rdw(page, rs + 584, true));
    try t.expectEqual(@as(usize, 0), rd16(page, rs + 672));
    try t.expectEqual(@as(usize, 8), rd16(page, rs + 674));
    try t.expectEqual(@as(usize, 4), rd16(page, rs + 676));
    try t.expectEqual(@as(usize, 0), rd16(page, rs + 684));
    try t.expectEqual(@as(usize, 20), rd16(page, rs + 686));
    try t.expectEqual(@as(usize, 8), rd16(page, rs + 688));
    try t.expectEqual(@as(usize, 0), rd16(page, rs + 678));
    try t.expectEqual(@as(usize, 0), rd16(page, rs + 690));
    try t.expectEqual(@as(usize, 0), rd16(page, rs + 696));
    try t.expectEqual(@as(usize, 12), rd16(page, rs + 698));
    try t.expectEqual(@as(usize, 8), rd16(page, rs + 700));
    try t.expectEqual(@as(usize, 0), rd16(page, rs + 702));
    try t.expectEqual(@as(usize, 28), rd16(page, rs + 704));
    try t.expectEqual(@as(usize, 8), rd16(page, rs + 706));
    try t.expectEqual(@as(usize, 3), rd16(page, rs + 750));
    try t.expectEqual(@as(usize, 10), rd16(page, rs + 752));
    try t.expectEqual(@as(usize, 2), rdw(page, rs + 776, true));

    // COUNTS.
    const counts = rdw(page, 40 + 2 * 24, true);
    const max_payload = @max(@max(lens[3] - 20, lens[4] - 20), @max(lens[5] - 20, lens[6] - 20));
    try t.expectEqual(max_payload, rdw(page, counts + 8, true));
    try t.expectEqual(@as(usize, 4), rdw(page, counts + 16, true));
    try t.expectEqual(@as(usize, 7), rd16(page, counts + 24));
    try t.expectEqual(@as(usize, 1804), rdw(page, counts + 112, true));
    try t.expectEqual(@as(u32, sig_col_attr), @as(u32, @intCast(rd32(page, counts + 120))));
    try t.expectEqual(@as(usize, 1), rdw(page, counts + 128, true));
    try t.expectEqual(@as(usize, 6), rdw(page, counts + 136, true));
    try t.expectEqual(@as(u32, sig_col_text), @as(u32, @intCast(rd32(page, counts + 160))));
    try t.expectEqual(@as(usize, 4), rdw(page, counts + 176, true));
    try t.expectEqual(@as(u32, sig_col_name), @as(u32, @intCast(rd32(page, counts + 200))));
    try t.expectEqual(@as(usize, 5), rdw(page, counts + 216, true));
    try t.expectEqual(@as(u32, sig_col_list), @as(u32, @intCast(rd32(page, counts + 240))));
    try t.expectEqual(@as(usize, 7), rdw(page, counts + 256, true));

    // COLUMN_LIST hash table.
    const list = rdw(page, 40 + 6 * 24, true);
    try t.expectEqual(@as(usize, 54), lens[6]);
    try t.expectEqual(@as(usize, 26), rdw(page, list + 16, true));
    try t.expectEqual(@as(usize, 2), rd16(page, list + 24));
    try t.expectEqual(@as(usize, 2), rd16(page, list + 26));
    try t.expectEqual(@as(usize, 1), rd16(page, list + 28));
    try t.expectEqual(@as(usize, 2), rd16(page, list + 30));
    try t.expectEqual(@as(usize, 2), rd16(page, list + 38));
    try t.expectEqual(@as(usize, 1), rd16(page, list + 40));

    // COLUMN_FORMAT widths/digits and text refs.
    const fmt1 = rdw(page, 40 + 7 * 24, true);
    const fmt2 = rdw(page, 40 + 8 * 24, true);
    try t.expectEqual(@as(usize, 12), rd16(page, fmt1 + 24));
    try t.expectEqual(@as(usize, 2), rd16(page, fmt1 + 26));
    try t.expectEqual(@as(usize, 0), rd16(page, fmt1 + 28));
    try t.expectEqual(@as(usize, 0), rd16(page, fmt1 + 30));
    try t.expectEqual(@as(usize, 0), rd16(page, fmt2 + 24));
    const text = rdw(page, 40 + 3 * 24, true);
    const base = text + 8;
    try t.expectEqual(@as(usize, lens[3] - 20), rd16(page, text + 8));
    try t.expectEqualStrings("COMMA", page[base + rd16(page, fmt1 + 48) ..][0..rd16(page, fmt1 + 50)]);
    try t.expectEqualStrings("$CHAR", page[base + rd16(page, fmt2 + 48) ..][0..rd16(page, fmt2 + 50)]);
    try t.expectEqualStrings("Identifier", page[base + rd16(page, fmt1 + 54) ..][0..rd16(page, fmt1 + 56)]);
    try t.expectEqualStrings("Text", page[base + rd16(page, fmt2 + 54) ..][0..rd16(page, fmt2 + 56)]);
    try t.expectEqualStrings("id", page[base + rd16(page, rdw(page, 40 + 4 * 24, true) + 18) ..][0..rd16(page, rdw(page, 40 + 4 * 24, true) + 20)]);
    try t.expectEqualStrings("        ", page[base + 20 ..][0..8]);
    try t.expectEqualStrings("DATASTEP", page[base + 28 ..][0..8]);

    const back = try read(a, bytes, "work.layout");
    try t.expectEqual(@as(usize, 2), back.rowCount());
    try t.expectEqualStrings("row", back.row(0)[1].str);
}

test "native format and informat names use SAS descriptor case" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("COMMA", formatNameInto(&buf, parseFormatSpec("comma12.2")));
    try std.testing.expectEqualStrings("DATE", formatNameInto(&buf, parseFormatSpec("Date9.")));
    try std.testing.expectEqualStrings("$CHAR", formatNameInto(&buf, parseFormatSpec("$char12.")));
}

test "AES round-trip preserves dataset label, informats, and format width/digits" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ds = try makeLayoutDataset(a, "work.meta", 2, 12);
    ds.label = "Encrypted Metadata";
    ds.setFormat("id", "COMMA12.2");
    ds.setFormat("txt", "$CHAR12.");
    ds.setInformat("id", "COMMA12.2");
    ds.setInformat("txt", "$CHAR12.");
    var cred = try Credential.init("DemoKey42");
    defer cred.deinit();
    const bytes = try writeWithOptions(a, ds, .{ .encryption = .aes, .credential = &cred });
    const back = try readWithOptions(a, bytes, "work.meta", .{ .credential = &cred });
    try t.expectEqualStrings("Encrypted Metadata", back.label.?);
    try t.expectEqualStrings("COMMA12.2", back.columns.items[0].format.?);
    try t.expectEqualStrings("COMMA12.2", back.columns.items[0].informat.?);
    try t.expectEqualStrings("$CHAR12.", back.columns.items[1].format.?);
    try t.expectEqualStrings("$CHAR12.", back.columns.items[1].informat.?);
    try expectSameDataset(ds, back);
}

test "AES/AES2 encrypted files round-trip and fail closed" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ds = try makeLayoutDataset(a, "work.enc", 300, 100);
    ds.ds_type = "CORR";

    try t.expectError(error.KeyRequired, writeWithOptions(a, ds, .{ .encryption = .aes }));
    var cred = try Credential.init("DemoKey42");
    defer cred.deinit();
    var wrong = try Credential.init("WrongKey1");
    defer wrong.deinit();

    for ([_]Encryption{ .aes, .aes2 }) |alg| {
        const bytes = try writeWithOptions(a, ds, .{ .encryption = alg, .credential = &cred });
        try t.expectEqual(alg, try detectEncryption(bytes));
        const marker = if (alg == .aes) "AES     " else "AES2    ";
        try t.expectEqualStrings(marker, bytes[0x140..0x148]);
        try t.expectError(error.KeyRequired, read(a, bytes, "work.enc"));
        try t.expectError(error.WrongKey, readWithOptions(a, bytes, "work.enc", .{ .credential = &wrong }));

        const back = try readWithOptions(a, bytes, "work.enc", .{ .credential = &cred });
        try expectSameDataset(ds, back);
        try t.expectEqual(@as(usize, 300), back.rowCount());

        const bad_check = try a.dupe(u8, bytes);
        bad_check[0x128] ^= 0xFF;
        try t.expectError(error.PasswordRequired, readWithOptions(a, bad_check, "work.enc", .{ .credential = &cred }));

        const bad_marker = try a.dupe(u8, bytes);
        @memcpy(bad_marker[0x140..0x148], "AESX    ");
        try t.expectError(error.UnsupportedEncryption, readWithOptions(a, bad_marker, "work.enc", .{ .credential = &cred }));

        if (alg == .aes2) {
            const bytes2 = try writeWithOptions(a, ds, .{ .encryption = alg, .credential = &cred });
            try t.expect(!std.mem.eql(u8, bytes[0x7c..0x9c], bytes2[0x7c..0x9c]));
        }
    }
}

test "AES/AES2 accept a 64-byte ENCRYPTKEY and an empty dataset" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var key: [64]u8 = undefined;
    @memset(&key, 'k');
    var cred = try Credential.init(&key);
    defer cred.deinit();
    const ds = try makeLayoutDataset(a, "work.k", 0, 8);
    for ([_]Encryption{ .aes, .aes2 }) |alg| {
        const bytes = try writeWithOptions(a, ds, .{ .encryption = alg, .credential = &cred });
        const back = try readWithOptions(a, bytes, "work.k", .{ .credential = &cred });
        try expectSameDataset(ds, back);
        try t.expectEqual(@as(usize, 0), back.rowCount());
    }
}

fn expectValueEqual(a: Value, b: Value) !void {
    const t = std.testing;
    switch (a) {
        .str => |s| {
            try t.expect(b == .str);
            try t.expectEqualStrings(s, b.str);
        },
        .num => |x| {
            try t.expect(b == .num);
            if (std.math.isNan(x)) {
                try t.expect(b.isMissing());
                try t.expectEqual(Value.missingChar(x), Value.missingChar(b.num));
            } else {
                try t.expectEqual(@as(u64, @bitCast(x)), @as(u64, @bitCast(b.num)));
            }
        },
    }
}

fn expectStreamMatchesRead(bytes: []const u8) !void {
    const t = std.testing;
    const alloc = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.sas7bdat", .data = bytes });
    const path = try tmp.dir.realPathFileAlloc(io, "sample.sas7bdat", alloc);
    defer alloc.free(path);

    var ref_arena = std.heap.ArenaAllocator.init(alloc);
    defer ref_arena.deinit();
    const ref = try read(ref_arena.allocator(), bytes, "work.sample");
    var sr = try StreamReader.open(alloc, io, path, "work.sample");
    defer sr.deinit();

    const sds = sr.dataset();
    try t.expectEqual(ref.columns.items.len, sds.columns.items.len);
    for (ref.columns.items, sds.columns.items) |a, b| {
        try t.expectEqualStrings(a.name, b.name);
        try t.expectEqual(a.type, b.type);
        try t.expectEqual(a.len, b.len);
        try t.expectEqual(a.format == null, b.format == null);
        if (a.format) |f| try t.expectEqualStrings(f, b.format.?);
        try t.expectEqual(a.informat == null, b.informat == null);
        if (a.informat) |f| try t.expectEqualStrings(f, b.informat.?);
        try t.expectEqual(a.label == null, b.label == null);
        if (a.label) |l| try t.expectEqualStrings(l, b.label.?);
    }
    try t.expectEqual(ref.label == null, sds.label == null);
    if (ref.label) |l| try t.expectEqualStrings(l, sds.label.?);
    try t.expectEqual(ref.ds_type == null, sds.ds_type == null);
    if (ref.ds_type) |ty| try t.expectEqualStrings(ty, sds.ds_type.?);
    try t.expectEqual(ref.rowCount(), sr.declaredRowCount());

    const values = try alloc.alloc(Value, ref.columns.items.len);
    defer alloc.free(values);
    for (ref.rows.items) |row| {
        try t.expect(try sr.nextRow(values));
        for (row, values) |a, b| try expectValueEqual(a, b);
    }
    try t.expect(!try sr.nextRow(values));

    if (ref.columns.items.len >= 2) {
        const proj = [_]usize{ ref.columns.items.len - 1, 0 };
        try sr.setProjection(&proj);
        for (ref.rows.items) |row| {
            try t.expect(try sr.nextRow(values[0..2]));
            try expectValueEqual(row[proj[0]], values[0]);
            try expectValueEqual(row[proj[1]], values[1]);
        }
        try t.expect(!try sr.nextRow(values[0..2]));
    }
}

test "sas7bdat StreamReader matches read on 32-bit and 64-bit files, with projection" {
    try expectStreamMatchesRead(@embedFile("testdata/hadley.sas7bdat"));
    try expectStreamMatchesRead(@embedFile("testdata/test7.sas7bdat"));
    try expectStreamMatchesRead(@embedFile("testdata/tagged_na.sas7bdat"));
    try expectStreamMatchesRead(@embedFile("testdata/stat_dataset001_cov_multipage.sas7bdat"));
}

fn cloneMetadata(a: std.mem.Allocator, src: *const Dataset, name: []const u8) !*Dataset {
    const ds = try a.create(Dataset);
    ds.* = Dataset.init(a, try a.dupe(u8, name));
    ds.label = if (src.label) |l| try a.dupe(u8, l) else null;
    ds.ds_type = if (src.ds_type) |t| try a.dupe(u8, t) else null;
    ds.crdate = src.crdate;
    ds.modate = src.modate;
    for (src.columns.items) |c| {
        const idx = try ds.addColumn(c.name, c.type);
        ds.columns.items[idx].format = if (c.format) |f| try a.dupe(u8, f) else null;
        ds.columns.items[idx].informat = if (c.informat) |i| try a.dupe(u8, i) else null;
        ds.columns.items[idx].label = if (c.label) |l| try a.dupe(u8, l) else null;
        ds.columns.items[idx].len = c.len;
    }
    return ds;
}

fn rawLayoutForMetadata(a: std.mem.Allocator, ds: *const Dataset) !struct { offs: []usize, widths: []usize, len: usize } {
    const offs = try a.alloc(usize, ds.columns.items.len);
    errdefer a.free(offs);
    const widths = try a.alloc(usize, ds.columns.items.len);
    errdefer a.free(widths);
    var len: usize = 0;
    for (ds.columns.items, 0..) |c, i| {
        offs[i] = len;
        widths[i] = if (c.type == .char) @max(c.len orelse 0, 1) else @sizeOf(f64);
        len += widths[i];
    }
    return .{ .offs = offs, .widths = widths, .len = len };
}

fn encodeRawRow(dst: []u8, row: []const Value, ds: *const Dataset, offs: []const usize, widths: []const usize) void {
    for (ds.columns.items, 0..) |c, i| {
        if (c.type == .char) {
            const s = switch (row[i]) {
                .str => |v| v,
                .num => "",
            };
            @memset(dst[offs[i]..][0..widths[i]], ' ');
            const n = @min(s.len, widths[i]);
            @memcpy(dst[offs[i]..][0..n], s[0..n]);
        } else {
            const x = switch (row[i]) {
                .num => |v| v,
                .str => std.math.nan(f64),
            };
            std.mem.writeInt(u64, dst[offs[i]..][0..8], @bitCast(x), .little);
        }
    }
}

test "sas7bdat StreamWriter round-trips known/unknown counts, metadata, and truncated numerics" {
    const t = std.testing;
    const alloc = t.allocator;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const src = try a.create(Dataset);
    src.* = Dataset.init(a, "work.src");
    src.label = "Stream label";
    src.ds_type = "COV";
    src.crdate = 2113284372.75;
    src.modate = 2113284372.75;
    _ = try src.addColumn("id", .num);
    _ = try src.addColumn("grp", .char);
    _ = try src.addColumn("val", .num);
    src.setLen("id", 4);
    src.setLen("grp", 5);
    src.setLabel("id", "Identifier");
    src.setLabel("grp", "Group");
    src.setLabel("val", "Value");
    src.setFormat("val", "BEST8.2");
    src.setInformat("grp", "$5.");
    const rows = [_][3]Value{
        .{ .{ .num = 1 }, .{ .str = "alpha" }, .{ .num = 1.25 } },
        .{ .{ .num = 2 }, .{ .str = "beta" }, Value.specialMissing('A') },
        .{ .{ .num = 3 }, .{ .str = "beta" }, Value.missing },
        .{ .{ .num = 4 }, .{ .str = "gamma" }, Value.specialMissing('_') },
    };
    for (rows) |r| try src.appendRow(&r);

    const meta = try cloneMetadata(a, src, "stream");
    const layout = try rawLayoutForMetadata(a, src);
    defer a.free(layout.offs);
    defer a.free(layout.widths);
    const raw = try alloc.alloc(u8, layout.len);
    defer alloc.free(raw);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);
    const path = try std.fs.path.join(alloc, &.{ dir_path, "out.sas7bdat" });
    defer alloc.free(path);

    var writer = try StreamWriter.prepare(alloc, meta);
    defer writer.deinit(io);
    try writer.openAtomic(io, path);
    for (rows) |r| {
        encodeRawRow(raw, &r, src, layout.offs, layout.widths);
        try writer.writeRawRow(raw);
    }
    try writer.finish();

    const bytes = try tmp.dir.readFileAlloc(io, "out.sas7bdat", a, .limited(1 << 20));
    const back = try read(a, bytes, "work.stream");
    try expectSameDataset(src, back);
    try expectStreamMatchesRead(bytes);

    // Zero-row files still carry the full schema and metadata.
    const zero_meta = try cloneMetadata(a, meta, "zero");
    var zw = try StreamWriter.prepare(alloc, zero_meta);
    defer zw.deinit(io);
    try zw.openAtomic(io, path);
    try zw.finish();
    const zbytes = try tmp.dir.readFileAlloc(io, "out.sas7bdat", a, .limited(1 << 20));
    const zback = try read(a, zbytes, "work.zero");
    try t.expectEqual(@as(usize, 0), zback.rowCount());
    try expectStreamMatchesRead(zbytes);
}

test "sas7bdat StreamReader refuses encrypted files before reading rows" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var key: [32]u8 = undefined;
    @memset(&key, 'k');
    var cred = try Credential.init(&key);
    defer cred.deinit();
    const ds = try makeLayoutDataset(a, "work.enc", 2, 8);
    const bytes = try writeWithOptions(a, ds, .{ .encryption = .aes, .credential = &cred });
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "enc.sas7bdat", .data = bytes });
    const path = try tmp.dir.realPathFileAlloc(t.io, "enc.sas7bdat", t.allocator);
    defer t.allocator.free(path);
    try t.expectError(error.KeyRequired, StreamReader.open(t.allocator, t.io, path, "work.enc"));
}

test "StreamWriter and StreamReader preserve all 28 SAS missing values" {
    const t = std.testing;
    const alloc = t.allocator;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var src = Dataset.init(a, "work.miss");
    src.crdate = 2113284372.75;
    src.modate = 2113284372.75;
    _ = try src.addColumn("v", .num);
    const letters = "_.ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    for (letters) |ch| {
        const v: Value = if (ch == '.') Value.missing else Value.specialMissing(ch);
        try src.appendRow(&.{v});
    }
    const meta = try cloneMetadata(a, &src, "stream");
    const layout = try rawLayoutForMetadata(a, &src);
    defer a.free(layout.offs);
    defer a.free(layout.widths);
    const raw = try alloc.alloc(u8, layout.len);
    defer alloc.free(raw);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);
    const path = try std.fs.path.join(alloc, &.{ dir_path, "missing.sas7bdat" });
    defer alloc.free(path);
    var writer = try StreamWriter.prepare(alloc, meta);
    defer writer.deinit(io);
    try writer.openAtomic(io, path);
    for (src.rows.items) |row| {
        encodeRawRow(raw, row, &src, layout.offs, layout.widths);
        try writer.writeRawRow(raw);
    }
    try writer.finish();
    const bytes = try tmp.dir.readFileAlloc(io, "missing.sas7bdat", a, .limited(1 << 20));
    const back = try read(a, bytes, "work.miss2");
    try expectSameDataset(&src, back);
    try expectStreamMatchesRead(bytes);
}

test "native layout rejects overflowing offsets, an impossible page and the first unsupported column" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ds = Dataset.init(arena.allocator(), "wide");
    _ = try ds.addColumn("id", .num);
    _ = try ds.addColumn("s", .char);
    for ([_]usize{ std.math.maxInt(usize), w_max_page_size }) |width| {
        ds.setLen("s", width);
        try t.expectError(error.Unsupported, StreamWriter.prepare(t.allocator, &ds));
    }
    ds.setLen("s", 32767);
    while (ds.columns.items.len < max_writer_columns) _ = try ds.addColumn("n", .num);
    const layout = try computeRowLayout(arena.allocator(), &ds);
    try t.expectEqual(max_writer_columns, layout.widths.len);
    _ = try ds.addColumn("extra", .num);
    try t.expectError(error.Unsupported, StreamWriter.prepare(t.allocator, &ds));
}

test "native descriptor stores SAS 9.4 x64 sort ranks and encoding without a sidecar" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ds = Dataset.init(a, "sorted");
    _ = try ds.addColumn("id", .num);
    _ = try ds.addColumn("grp", .char);
    ds.setLen("grp", 12);
    ds.setLen("id", 4);
    ds.setInformat("id", "4.");
    ds.encoding = 62;
    ds.sorted_by = &.{ .{ .name = "grp", .desc = false }, .{ .name = "id", .desc = true } };
    ds.sorted_nodupkey = true;

    const bytes = try write(a, &ds);
    const page = bytes[rd32(bytes, 200)..];
    const rs = rdw(page, 40, true);
    const names = rdw(page, 40 + 4 * 24, true);
    try t.expectEqual(@as(u8, 62), bytes[70]);
    try t.expectEqual(@as(usize, 12), rdw(page, rs + 112, true));
    try t.expectEqualSlices(u8, &.{ 2, 0, 130, 0, 2, 0 }, page[rs + 756 ..][0..6]);
    try t.expectEqual(@as(u8, 130), page[names + 22]);
    try t.expectEqual(@as(u8, 1), page[names + 30]);
    const back = try read(a, bytes, "read");
    try t.expectEqual(ds.encoding, back.encoding);
    try t.expectEqualStrings("4.", back.columns.items[0].informat.?);
    try t.expect(back.sorted_nodupkey);
    try t.expectEqualStrings("grp", back.sorted_by.?[0].name);
    try t.expect(back.sorted_by.?[1].desc);

    ds.sorted_nodupkey = false;
    ds.sorted_noduprec = true;
    const rec = try read(a, try write(a, &ds), "rec");
    try t.expect(rec.sorted_noduprec and !rec.sorted_nodupkey);

    // Duplicate or incomplete ranks cannot justify a sort record.
    page[names + 22] = 1;
    try t.expect((try read(a, bytes, "duplicate")).sorted_by == null);
    page[names + 22] = 0;
    try t.expect((try read(a, bytes, "missing")).sorted_by == null);
}
