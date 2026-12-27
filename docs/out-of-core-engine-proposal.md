# Proposal: Larger-Than-RAM Execution for OpenSAS

To really make OpenSAS a genuine drop-in replacement for SAS 9.4, handling datasets larger than RAM needs to be a priority. Alongside reliability, being able to grind through huge files without running out of memory is *the* main reason organisations keep paying for SAS — it's definitely not the beautiful syntax! 

Right now, OpenSAS stops working the moment a workload gets too big for memory. I built a small, self-contained prototype on a branch to prove we can fix that in pure Zig without breaking the browser build, losing SAS 9.4 accuracy, or rewriting all ~100 statistical procedures at once.



## Why OpenSAS hits RAM limits today

Four things in the current engine force everything into memory:

1. **Whole files are read upfront (capped at 2 GB).** Before step 1 even runs, `loadLibInputs` scans for `lib.ds` names and loads the entire file into RAM. Nothing is written back to disk until the whole program ends.
2. **Memory is never freed mid-run.** `main()` passes a single `ArenaAllocator` to the entire session, so every intermediate dataset and temporary copy stays in RAM until the process exits.
3. **Rows are expensive in memory.** `Dataset` stores a list of row pointers pointing to 16-byte tagged unions, with every string copied separately. On a 6-column clinical-style table that's 60 bytes/row raw, it takes **296.7 bytes/row** in RAM — nearly 5× bloat before you even start sorting or joining.
4. **Core operations assume everything fits in RAM.** `PROC SORT` sorts the whole table in memory, `PROC SQL` keeps join and `GROUP BY` hash tables in memory, and even `(where=...)` / `(keep=...)` options clone the whole table before passing it to a procedure.

One catch: about 100 statistical procedures under `src/stat/` read `ds.rows` directly (2,368 references across 299 files). That means a giant big-bang rewrite is the wrong move — we want a clean foundation we can roll out in small steps.

---

## The idea (and a quick note on DuckDB)

The general design takes inspiration from how [DuckDB](https://github.com/duckdb/duckdb) handles larger-than-RAM queries (MIT-licensed). To be clear: **no DuckDB code was copied** — everything in the prototype is written from scratch in pure Zig with zero external dependencies, using standard database techniques. If any future PR does adapt code directly from DuckDB, the MIT license is compatible with OpenSAS's Apache-2.0 license and we'll include full attribution and license notices where used.

Because SAS 9.4 only has two storage types — 8-byte `f64` numbers (with all 28 special missings packed into NaN payloads) and fixed-length blank-padded text — I believe we only need four small building blocks:

1. **A memory-budgeted block pool (`src/engine/buffer_pool.zig`).** Data lives in 64 KB blocks with a hard memory cap. When RAM fills up, the least-recently-used blocks spill to a uniquely named temp file inside the `WORK` directory and are reloaded only when needed. Cleanup removes only the pool's own file, never pre-existing directory contents. (When there's no filesystem, like in the `wasm32-wasi` browser build, it automatically falls back to RAM so the web playground keeps working unchanged.)
2. **Tightly packed columnar storage (`src/engine/column_table.zig`).** Each column packs straight into those 64 KB blocks — raw `f64` bits and space-padded character bytes, with no per-cell wrappers or per-string heap copies. Scanners only load the columns a step actually reads and only keep one block per column pinned at a time.
3. **External merge sort (`src/engine/external_sort.zig`).** Sorts chunks that fit in memory, writes sorted runs to disk, and merges them back in order (matching SAS missing-value ordering, blank-padding, `SORTSEQ=LINGUISTIC`, `NODUPKEY`, and stable tie-breaking). Old runs are deleted immediately after merging to keep disk use down.
4. **Bucket-to-disk hash grouping (`src/engine/hash_agg.zig`).** Splits rows into hash buckets on disk, gives each bucket's hash table a strict byte budget (`group_memory_budget`, defaulting to a quarter of the pool budget), and aggregates one bucket at a time in a temporary arena that gets wiped before moving to the next bucket (`N`, `SUM`, `MEAN`, `MIN`, `MAX`, following SAS missing-value rules). If a bucket's hash state exceeds its budget, only that bucket is re-partitioned with more hash bits and retried; if it still cannot fit at the depth limit, the call returns `error.AggMemoryBudgetExceeded` instead of growing without bound.

---

## Proof of concept: real numbers

The prototype lives on branch [`feat/out-of-core-engine-poc`](https://github.com/serband/opensas/tree/feat/out-of-core-engine-poc) under `src/engine/` without modifying any existing interpreter paths. You can run it yourself with:

```sh
zig build test-ooc
zig build demo-ooc -Doptimize=ReleaseFast
```

### 1. Memory footprint (200,000 rows, 6 columns, 60 B/row raw = 11.4 MB)

Measured with a live `CountingAllocator` wrapper:

| Storage | Real RAM Used | Bytes / Row | Improvement |
|---|---:|---:|---:|
| Current `Dataset` (arena rows) | 62.9 MB | 329.7 B/row | — |
| New `ColumnTable` (in RAM) | 11.6 MB | 61.0 B/row | **5.40× smaller** |

### 2. Exact match with current OpenSAS (10,000 rows, 256 KB spill cap)

I fed the exact same messy dataset — duplicate keys, mixed case, trailing blanks (`"a"` vs `"a  "`), special missing values (`._`, `.`, `.A`, `.M`, `.Z`), negative/zero/positive numbers, and an all-missing group (`N=0`) — through OpenSAS's **actual** `proc.runSort`, `sql.run`, and `proc.runMeans`, and checked every output cell against the disk-spilling engine:

| Procedure | Compared | Spilled Work | Diffs | Result |
|---|---:|---:|---:|---|
| `PROC SORT` (ASCII, desc, stable tie-break) | 10,000 rows | 3 runs | **0** | PASS |
| `PROC SORT` (`SORTSEQ=LINGUISTIC`, stable) | 10,000 rows | 3 runs | **0** | PASS |
| `PROC SORT` (`NODUPKEY`, stable) | 19 groups | 3 runs | **0** | PASS |
| `PROC SQL GROUP BY` (`N`/`SUM`/`MEAN`/`MIN`/`MAX`) | 19 groups | 8 buckets | **0** | PASS |
| `PROC MEANS NWAY CLASS OUT=` | 19 groups | 8 buckets | **0** | PASS |

Parity here is against the current OpenSAS interpreter, not a new SAS 9.4 capture. The PoC's `SORTSEQ=LINGUISTIC` path currently performs ASCII case-folding only; full SAS collation coverage remains a follow-up before it should be treated as byte-for-byte validated.

### 3. Larger-than-RAM pipeline (2,000,000 rows under a 12 MB buffer-pool cap)

A 4-stage SAS-style workflow over **114.4 MB** of raw data (which would take **~628.9 MB** in today's `Dataset`), squeezed into a **12 MB** buffer-pool budget plus a 1.5 MB per-partition group-hash budget:

| Stage | Time | Result | Peak Real RAM |
|---|---:|---|---:|
| 1. Generate (`DATA` `OUTPUT`) | 0.10s | 2,000,000 rows (114.4 MB raw) | 12.2 MB |
| 2. Filter + compute (`SET` + `WHERE`) | 0.09s | 1,718,287 rows kept (72.1 MB raw) | 12.4 MB |
| 3. External sort (`PROC SORT`) | 0.66s | 14 runs, 1 merge pass (`PASS`) | 12.4 MB |
| 4. Group summary (`MEANS` / `GROUP BY`) | 0.12s | 50,000 groups, 16 buckets (`PASS`) | 13.2 MB |
| **Total** | **0.97s** | **ALL PASS** | **13.2 MB** |

The buffer pool stayed strictly at **12.0 MB**; peak total live heap was **13.2 MB**, inside the combined **13.5 MB** cap (12 MB pool + 1.5 MB per-partition hash budget, plus small scanner/scratch allocations). The measured peak group-hash arena was **0.9 MB** against its 1.5 MB budget. The run spilled **367.6 MB** to disk, reloaded **349.9 MB**, peaked at a **217.4 MB** temp file, and cleaned up its own spill file automatically on exit. Timings and byte counts are from one local ReleaseFast run and will vary by machine.

---

## Suggested roadmap (5 PRs)

Each step keeps `zig build gate` and `zig build wasm` green and can be reviewed on its own:

1. **Core primitives (`src/engine/`):** This prototype (block pool, columnar storage, external sort, hash aggregation, and parity tests). Purely additive — zero change to existing behaviour.
2. **Streaming file I/O:** Read and write `.sas7bdat`, `.xpt`, `.csv`, and `INFILE` page-by-page, load datasets when a step actually needs them instead of all upfront, and remove the 2 GB file cap.
3. **Better memory lifetime + streaming DATA step:** Split the single process-long arena into session metadata, per-step scratch memory (freed after each step), and the bounded block pool. Stream `SET`, `MERGE`, `UPDATE`, `OUTPUT`, and `WHERE` through the new tables while keeping a compatibility bridge so all ~100 statistical procedures keep working untouched.
4. **Disk-backed `PROC SORT`:** Hook `external_sort` into `PROC SORT`, honouring `SORTSIZE`, `NODUPKEY`/`NODUPREC`, `DUPOUT=`, and `SORTSEQ=LINGUISTIC`.
5. **Disk-backed `PROC SQL`, `MEANS`/`SUMMARY`, and `FREQ`:** Wire bucket-to-disk grouping and joins into `sql.zig` and `proc.zig`, and filter `(where=...)` / `(keep=...)` options on the fly instead of cloning whole tables.

---

## Open questions

1. **Default memory limits:** What defaults make sense for `MEMSIZE` and `SORTSIZE` (e.g. 256 MB, or a fraction of system RAM, overridable via `OPTIONS`)?
2. **Temp spill folder:** Should `WORK` spill files live in the OS temp directory (`TMPDIR`/`TEMP`) by default, with a flag or option to override?
3. **Rollout:** Prefer turning each PR on directly behind `zig build gate`, or gating behind an opt-in flag until we've benchmarked small everyday programs too?
4. **Stat procedures (`src/stat/`):** Happy to leave them on the compatibility bridge for now and only migrate high-volume ones (like `REG`/`GLM`/`MIXED`) if real workloads need it?

Most importantly: based on what's above, do you agree with this proposal and the 5-PR plan — or is there anything you'd want changed before I start opening PRs?
