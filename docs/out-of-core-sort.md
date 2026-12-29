# Out-of-core PROC SORT (`OPTIONS MEMSIZE=`)

This is the second slice of the roadmap in
[GH#123](https://github.com/kirha-ai/opensas/issues/123). It adds the reusable
out-of-core engine primitives and makes `PROC SORT` use them when the user opts
in with `OPTIONS MEMSIZE=`.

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

## Current scope

This PR wires the **sort** path. The input `Dataset` is still materialized in
RAM by the interpreter's existing row-oriented storage; streaming `.sas7bdat`/
`.xpt`/`.csv` I/O and a streaming DATA step are later PRs in the GH#123
roadmap. So `MEMSIZE` currently bounds the sort engine's working set, not the
total memory of the whole program.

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
  encrypted-member refusal, and spill directory policy.
- Corpus fixtures run `PROC SORT` with `MEMSIZE=64K` and compare the listing
  with the ordinary in-memory path.
