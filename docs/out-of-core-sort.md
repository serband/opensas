# Out-of-core PROC SORT (`OPTIONS MEMSIZE=`)

This covers the out-of-core engine and bounded `PROC SORT` work from
[GH#123](https://github.com/kirha-ai/opensas/issues/123). The opt-in is
`OPTIONS MEMSIZE=`.

## Enabling it

```sas
options memsize=256m;
proc sort data=work.big out=work.sorted; by subject visit; run;
```

`MEMSIZE=` accepts bytes, or a number with a `K`/`M`/`G`/`T` suffix. `MEMSIZE=0`
and `MEMSIZE=MAX` clear it again. There is **no default memory limit**: when
`MEMSIZE` is not set, `PROC SORT` uses the existing in-memory path unchanged.
Malformed or overflowing values fail without changing an already-set budget.

`MEMSIZE` is the memory budget for the sort engine's working set (packed
columns, sort runs, merge buffers, and the block pool). If the requested budget
is smaller than the minimum workspace needed for the dataset's column count and
cell widths, the step fails loudly with an explanation instead of silently
exceeding the limit. The budget covers the packed columns, sort-run buffers,
merge head/previous-row buffers, and the block pool.

The existing `PROC SORT` surface is preserved in both modes: `OUT=` and
in-place sorting, `BY` / `DESCENDING`, `WHERE=` and input dataset options,
`KEEP=`/`DROP=`/`RENAME=`, `NODUPKEY` / `NODUPREC` / `DUPOUT=`,
`SORTSEQ=ASCII|LINGUISTIC`, labels/formats, sort metadata, and write-back.
Tie order remains stable.

## Spill files and privacy

Spill files can contain unencrypted row data. The engine therefore:

- chooses the spill directory in this order: an explicit `--work-dir <dir>`,
  then `TMPDIR`, `TEMP`, `TMP`, then the platform temp directory (`/tmp` on
  Unix, `C:\Windows\Temp` on Windows). The process current directory is not
  used implicitly: it may be a repository, synced folder, or network filesystem.
  An explicit `--work-dir` is fail-closed: if it is missing or cannot be used,
  the sort stops instead of falling back to a temp directory;
- creates a uniquely named file there, with owner-only permissions on POSIX;
- requires the create-then-unlink step to succeed before sorting; on POSIX the
  name disappears immediately while the open descriptor remains usable, and on
  Windows filesystems that support POSIX delete the same happens (Zig opens
  the handle with delete sharing). Filesystems that only support delete-pending
  keep the name until the handle closes, which the OS also does after a crash;
- fails the sort rather than running without that cleanup guarantee;
- leaves all pre-existing files and directories untouched.

On a platform with no filesystem (`wasm32-wasi` in the browser demo), the same
tables and sort code fall back to the in-memory backing store.

## Streaming disk-to-disk PROC SORT

With `MEMSIZE=` set and native I/O available, `PROC SORT` can bypass the
interpreter's row-oriented `Dataset` entirely for an unloaded directory-libref
member. The fast path is:

```text
.sas7bdat / .xpt page stream -> ColumnTable -> externalSort -> .sas7bdat page stream
```

The streaming `.sas7bdat` reader reads the header and META/MIX pages once and
then one observation page at a time. Its writer reuses the standard metadata
builder, streams DATA pages, and patches the final row/page counts and locations
at finish. The `.xpt` reader/writer use the same fixed-stride raw-row interface
(IBM float conversion stays at the file boundary). Both support projection so
dropped input columns are never decoded or spilled.

The fast path is deliberately conservative. It is used only for an unloaded
input member (`.sas7bdat` preferred, then `.xpt`), a directory libref output
that is in-place or a disk `OUT=`, and supported options:

- `BY`, `DESCENDING`, `_ALL_`, `_NUMERIC_`, `_CHARACTER_`;
- `SORTSEQ=ASCII|LINGUISTIC`;
- `NODUPKEY`, `NODUPREC`;
- input/output dataset `KEEP=`, `DROP=`, and `RENAME=`.

`WHERE=`, `OUT=_NULL_`, `DUPOUT=`, `OUT=work.x`, an already-loaded input, a
single-file libref, encrypted input, and any unsupported option fall back to the
PR 2 Dataset bridge transparently. An encrypted input still fails with the same
loud error before any spill or output is written.

The output is a newly written native `.sas7bdat` member (including when the
input was `.xpt`). Its atomic replacement leaves an existing destination
byte-for-byte untouched until the completed file is committed. Stale `.csv`
sidecars are removed, `.labels` metadata is rewritten, and any stale in-memory
member with the destination name is retired so a later step reloads the new
file. Unfiltered in-place sorts do not advance `&SYSLAST`/`&SYSNOBS`, matching
the ordinary in-memory path.

## Current scope

The streaming fast path above avoids materializing a `Dataset` or a whole file
image, and the `MEMSIZE` accounting includes the reader/writer page buffers and
raw-row scratch buffers as well as the sort engine. Cases that fall back to the
PR 2 bridge still materialize the input via the interpreter's existing
row-oriented storage; streaming DATA-step and general file-I/O integration are
later GH#123 work. `MEMSIZE` is therefore not a total program-memory cap for
fallback cases.

`MEMSIZE=` cannot be used to sort an encrypted input member: the engine would
have to spill decrypted rows. Such a sort fails loudly; without `MEMSIZE`,
encrypted members continue to sort through the existing in-memory path.
`SORTSIZE=` remains accepted as an inert system option for now; `MEMSIZE=` is
the single opt-in for this slice.

## Verification

- Unit tests cover the buffer pool's hard memory limit and spill integrity,
  packed column storage (including all 28 SAS special missing values), external
  merge sort parity against the interpreter's stable sort, the exact
  single-run `NODUPKEY` boundary, the Dataset bridge, `MEMSIZE` parsing/reset,
  encrypted-member refusal, and spill directory policy. Streaming reader/writer
  tests compare `.sas7bdat` files (32-bit and 64-bit, truncated numerics and all
  special missings) and `.xpt` files cell-for-cell with the existing readers,
  including projection and metadata.
- A 220,000-row, roughly 17 MB `.sas7bdat` is stream-generated under a 2 MB
  `MEMSIZE` budget; the heap-peak assertion wraps the streaming sort in a
  counting allocator and requires the peak to stay well below the file size,
  then re-reads the sorted file to verify count, order, tie stability, and
  metadata.
- Corpus fixtures run `PROC SORT` with `MEMSIZE=64K` and compare the listing
  with the ordinary in-memory path.
