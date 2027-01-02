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

## Opting into parallel sorting

```sas
options memsize=2m;
proc sort data=lib.events out=work.first equals threads nodupkey;
  by group descending score;
run;
```

On the native streaming path, `THREADS` requests one helper alongside
the calling thread. `NOTHREADS` and the default run serially. Eligibility
requires packed runs, at least 1,024 rows in the run and room under
MEMSIZE for the helper and a spill page. The [shared ordering
operator](shared-execution.md#parallel-run-sorting) checks the budget
before starting the helper. Short runs, columnar spills, resident
inputs and WebAssembly remain serial. `OPENSAS_PLAN=1` reports the
actual worker count, parallel runs and reserved worker bytes.

Each thread sorts a consecutive part of the same index array. When two
keys tie, the earlier part supplies the next row. The disk merger uses
the same rule across runs. With NODUPKEY, the first input observation
for each key survives. See the [small checks](engine-testing.md#parallel-sort-checks).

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
.sas7bdat / .xpt reader -> column batches -> sorted runs -> merge -> .sas7bdat writer
```

The streaming `.sas7bdat` reader scans for metadata pages before decoding
observations one page at a time. Schema binding and the batch scan use the
same open file. Both file readers feed the [shared batch engine](shared-execution.md).
XPORT can finish with a partial batch. The ordered row adapter keeps unread
rows for the next sort run. A single run goes straight to the output
writer. For larger sorts with rows up to 4 KiB, the native engine writes
packed runs sequentially to a private file. All initial runs except the
last have the same row count, so the merger computes their offsets without
keeping a growing directory in memory. Intermediate passes alternate
between two regions of the file and reuse fixed buffers. Wider records
use columnar blocks. The final merge feeds the native SAS7BDAT
writer directly. It reuses the standard metadata builder, streams DATA
pages, and patches the final counts and locations at finish. The `.xpt` reader/writer use the same fixed-stride raw-row interface
(IBM float conversion stays at the file boundary). Both support projection so
dropped input columns are never decoded or spilled.

The streaming path accepts an unloaded directory input
(`.sas7bdat` preferred, then `.xpt`) or a [disk-backed WORK member](shared-execution.md#session-work-storage).
It can sort in place or write to a directory or WORK with these options.

- `BY`, `DESCENDING`, `_ALL_`, `_NUMERIC_`, `_CHARACTER_`;
- `SORTSEQ=ASCII|LINGUISTIC`;
- `NODUPKEY`, `NODUPREC`, `EQUALS`, `THREADS`, `NOTHREADS`;
- input/output dataset `KEEP=`, `DROP=`, and `RENAME=`.

`WHERE=`, `OUT=_NULL_`, `DUPOUT=`, an input held in memory, a
single-file libref, a destination with an existing `.xpt` member, encrypted
input, and any unsupported option fall back to the
PR 2 Dataset bridge transparently. An encrypted input still fails with the same
loud error before any spill or output is written.

For a directory library the output is a newly written native `.sas7bdat` member (including when the
input was `.xpt`). Its atomic replacement leaves an existing destination
byte-for-byte untouched until the completed file is committed. Stale `.csv`
sidecars are removed, `.labels` metadata is rewritten, and any stale in-memory
member with the destination name is retired so a later step reloads the new
file. Subsequent OPEN calls see the replacement while existing cursors
retain their original rows. A procedure with no DATA= can load the streamed
output on demand. Unfiltered in-place sorts do not advance `&SYSLAST`/`&SYSNOBS`, matching
the ordinary in-memory path.

## Current scope

The streaming fast path above avoids materializing a `Dataset` or a whole file
image, and the `MEMSIZE` accounting includes the reader/writer page buffers and
raw-row scratch buffers as well as the sort engine. Cases that fall back to the
Dataset bridge still materialize the input and the owned result.
Only BY columns and eight-byte row references enter the shared sorter.
The procedure applies duplicate handling to the restored full rows. A sequential DATA step can now supply a native input
to the sort as described below. The budget does not bound total process
memory or ordinary interpreter fallbacks.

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
  counting allocator and requires the peak to stay within 2 MiB,
  then re-reads the sorted file to verify count, order, tie stability, and
  metadata.
- Corpus fixtures run `PROC SORT` with `MEMSIZE=64K` and compare the listing
  with the ordinary in-memory path.

## Measuring a streaming sort

From the checkout root on macOS or Linux, after building the CLI, run:

```sh
python3 scripts/bench_engine.py --rows 100000 --mib 2
```

The script creates a native template and generates an invented dataset with
three numeric columns and a 64-byte character column. It runs the sort in a
separate process and checks every stored value and the exact order of ties
using a Python reader specific to this fixture. It removes the generated
files on exit. A fallback to the ordinary path fails the benchmark.

Set `OPENSAS_SORT_STATS=1` to log one line per completed streaming sort on
stderr. It reports output rows, initial runs, merge passes, peak resident
pool bytes, spill bytes written and read, and the highest spill file extent
in bytes. The benchmark also reports elapsed sort time and peak process RSS.
Pool usage excludes run buffers, page buffers and interpreter allocations.
RSS includes the executable and allocator overhead. Spill counters measure
logical file I/O, not physical SSD writes.

## Streaming a DATA step into SORT

With a directory library containing a native, uncompressed `src.sas7bdat`
and a fresh destination, the following job writes `stage.sas7bdat` one page
at a time. The next step sorts that file directly. The intermediate member
is a real, reusable SAS dataset. The stages execute sequentially.

```sas
libname o '.';
options memsize=64m;
data o.stage;
  set o.src;
  where mod(id, 2) = 1;
  measure = measure + 7;
run;
proc sort data=o.stage out=o.dst;
  by k;
run;
```

The fast path accepts one sequential SET, MERGE or UPDATE listing named WORK
tables or unloaded native directory members. See [concatenated SET](shared-execution.md#concatenated-set)
for source order, repeated inputs and character lengths. The target can
be WORK, an eligible native directory member or `DATA _NULL_`. The planner
checks the tokens and parsed statements before execution. The executor
sees each source descriptor without an observation list. It compiles the PDV as usual,
takes observations from column batches and packs the output at each OUTPUT.
The WHERE statement uses its own source variables. Rejected rows do not
advance the DATA step iteration counter. Retained character data survives
the next read even when its source buffer is reused.

- Supported statements include LENGTH, RETAIN, WHERE, assignments before
  or after SET, subsetting IF, IF/THEN/ELSE, DELETE, unnamed OUTPUT, KEEP, DROP,
  RENAME, LABEL, FORMAT, INFORMAT, simple DO groups, sum statements,
  PUT and PUTLOG. The function list is in `src/engine/stream_step.zig`.
- SET accepts per-member IN=, OBS= and FIRSTOBS= plus END= and NOBS=.
  WHERE filters before the limits, BY and END=. NOBS= reports the
  combined physical count. With BY or END= the executor
  looks one qualifying observation ahead. FIRST. and LAST. propagate from
  the first changing key through the remaining keys. NOTSORTED allows
  separate runs of the same value. DESCENDING reverses the order check.
- LAGn and DIFn advance each call site's queue only when the call executes.
  Character queues own their bytes and release each entry on removal.
  The filter and RETAIN initializers cannot use these queues on this path.
- [Ordered match-merge](shared-execution.md#ordered-match-merge) and
  [positional MERGE](shared-execution.md#positional-merge) use one cursor
  per input, including repeated names and mixed WORK and native tables.
  Without BY, input order is preserved and the longest input determines
  the number of iterations.
- [Ordered UPDATE](shared-execution.md#ordered-update) shares those
  cursors. Multiple changes to one master run the program once per
  transaction. The automatic write follows the last change. Input
  members accept IN= and separate FIRSTOBS= and OBS= limits.
- Multiple SET statements, multiple SET inputs with BY, POINT=, iterative
  loops, other dataset options, FIRSTOBS=MAX, previously loaded permanent
  inputs and unsupported file types use the ordinary interpreter. This
  can load the entire file. A descriptor with unknown character widths
  also returns to the ordinary writer before any temporary output opens.
- A streaming DATA step checks its input/output pages, writer prefix,
  batches, row buffers, queue payloads, WHERE scratch and evaluator scratch
  against MEMSIZE. Interpreter state, the diagnostic log and session
  descriptors are additional.
  A program generating a message per row can grow the session log.
- A short read or failed execution discards the temporary native file.
  Publication refuses to replace a file created while the step ran. As
  with streamed SORT, a native output has no CSV mirror. Label sidecars
  are written separately after native publication.

Set `OPENSAS_STEP_STATS=1` to report `rows_in`, `rows_out` and
`buffer_bytes` on stderr or `fallback=ordinary` for a declined DATA step
under MEMSIZE. The buffer value is now the peak of tracked allocations.
These counters are silent by default. To exercise DATA, SORT and SUMMARY,
their counters, fresh-process readback and independent validation,
run the following from the checkout root.

```sh
python3 scripts/bench_engine.py --pipeline --rows 100000 --mib 2
```

This checks every surviving ID, key, adjusted measure, padded character
value and original order within tied keys. Input generation, verification
and the second process are outside the measurement. Throughput counts
input rows per second. Temporary inputs and outputs are removed on exit.
