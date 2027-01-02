# Shared batch execution

With MEMSIZE set, the CLI first checks which steps can operate on files
directly. Eligible SET, MERGE and UPDATE steps, SORT, SUMMARY, MEANS and SQL share a batch
scanner. External INPUT uses a sequential record reader. Both routes use
the same memory budget. Each step releases its resources before the
next one runs. Permanent files remain usable by later programs. Eligible
WORK tables can stay on disk between steps in the same session.

```text
native file, XPORT (SORT), WORK file or table in RAM
                 |
          project columns
                 |
           batch.Scan
                 |
     +-----------+--------------+
     |           |              |
  DATA step     SORT      SUMMARY / MEANS / SQL
  ordered       stable    hash groups or
  evaluator     order     stable order + fold
     |           |              |
     +-----------+--------------+
                 |
          output consumer
```

A DATA step driven by SET reads all incoming columns. It borrows observations from the
current batch in order. WHERE runs before the iteration counter advances.
The existing evaluator controls RETAIN, DELETE, assignments and OUTPUT.
A single qualifying observation of lookahead lets BY and END= work across
batch boundaries. LAG and DIF retain a queue per call site. A `DATA _NULL_`
target discards rows without creating a table. PUT lines still accumulate
in the diagnostic log, so logging every row can use substantial memory.
The supported subset is listed in [Streaming a DATA step into SORT](out-of-core-sort.md#streaming-a-data-step-into-sort).

SORT and the grouped procedures share `src/engine/order.zig`. Its stable
merge sends results directly to the consumer. Native SORT keeps the
original reader open from binding through execution. XPORT permits a
short final batch because it has no declared observation count. For a
table in memory, SORT moves the BY keys and row numbers through the sorter.
It rebuilds the row order from the references after the merge succeeds.
The output table owns its data independently of the source.

For SUMMARY and MEANS the procedure layer binds names, decides whether
missing keys participate and asks the existing MEANS code to produce an
empty output descriptor. The engine receives column positions, a filter
and an output consumer.

### Parallel run sorting

[PROC SORT with THREADS](out-of-core-sort.md#opting-into-parallel-sorting)
opts into two-way sorting on the native packed path. The calling thread
owns the [budget](../src/engine/budget.zig), file handles, scans, spill
buffers, output and diagnostics. It charges the helper's requested stack,
signal stack allowance and control structure to the enclosing budgets
before starting the thread. The check leaves room for the writer's page.
A tight budget retains the original serial run size. The charge is part of
the reported operator peak. OS and runtime overhead still affect process RSS.

[The helper](../src/engine/run_sort.zig) reads immutable rows and sorts
only its half of the index array. The coordinator sorts the other half.
Both parts drain in stable order directly to the run writer or final sink,
without another array of indices. The same helper handles subsequent full
runs. Each handoff finishes before the buffer is reused. On cancellation
the coordinator waits for the active sort to finish, joins the helper and
releases its reservation before freeing the borrowed buffers.

The [disk merge](../src/engine/external_sort.zig) starts after worker
shutdown. Its queue, pages, row heads and duplicate comparison buffer use
the same operator allocator. Scanning, merging and publication stay serial.
SQL, statistical procedures and the resident Dataset bridge continue to
request serial ordering. See [the checks](engine-testing.md#parallel-sort-checks).

## External text files

An eligible DATA step opens the file only after the executor has checked
its output schema. A path or a FILENAME reference can supply the records.
This example runs from the checkout root.

```sas
options memsize=256k;
filename raw "tests/corpus/infile_dsd.dat";
data imported;
  infile raw dsd firstobs=2 truncover end=done length=n;
  input name $ note :$9.;
  last=done;
  bytes=n;
run;
data _null_;
  set imported;
  put name= note= bytes= last=;
run;
```

The [reader](../src/engine/text_input.zig) uses a 16 KiB transport buffer
and a history window sized to the largest numeric `#n`, with a minimum
of one record. Each slot is capped by LRECL and any smaller LINESIZE.
It counts bytes across refills and discards excess bytes as it reads.
The executor still interprets the INPUT list, column ranges, informats,
delimiters and quotes. FLOWOVER saves any character fields that borrow
the current record before replacing it. A retained character value is
copied before its slot is reused. END= looks ahead by one byte.
FIRSTOBS= skips records and OBS= names the absolute last record.
A failure after reading starts discards staged WORK rows without replay.

The plan needs one external INFILE. It admits one top-level INPUT, a
consecutive INPUT that resumes a held `@` or `@@` record, a STOP guard
before the first read, and a conditional bare `INPUT` that releases an
exhausted held line. `@`, `@@`, `/` and `#n` stay on this path. `#0` and
an overflowing `#n` fail before reading. Independent INPUT statements,
other conditional reads, mixed SET and INPUT steps, variable `#` pointers
and `INFILE N=` stay on the ordinary route. D08 tracks those remaining
drivers. It supports FLOWOVER, MISSOVER, TRUNCOVER and STOPOVER. PAD uses
LRECL as the logical length. Fixed fields can read virtual blanks.
A reference to `_INFILE_` materializes a padded image in per-row scratch.
PAD combined with DSD, an explicit delimiter or LINESIZE stays on
the ordinary route.
The strict switch below can reject unsupported steps before opening the input. A record buffer too large
for MEMSIZE raises an error. Session metadata, listings and diagnostic
logs can use additional memory.

An unguarded TRUNCOVER `@@` read that cannot leave an exhausted record
raises an OpenSAS error. SAS 9.4 M9 can stay on that record. Keep an
explicit `if _n_>N then stop` guard in held-record experiments.
For an exhausted record, the executor accepts a direct `IF ... THEN STOP`
only when execution reached the test on this iteration and the stop
iteration is still ahead. It recognizes `_N_` equal to an integer or
above a fixed numeric threshold (`>` or `>=`), with either operand order.
A skipped test or a missed equality gives no protection. A bare INPUT
can instead release the record.

With `OPENSAS_PLAN=1` the log shows `scan=infile`. The `rows` counter
counts physical records within the selected window. `selected` counts
completed INPUT statements, so a FLOWOVER read may use several rows
for one observation. This source uses no input batches. WORK output
uses the same staged writer as SET.

### Follow-up for external sources

[Issue 137](https://github.com/kirha-ai/opensas/issues/137) combines
downloads, ZIP members, CSV records and workbook import. The record
reader accepts a buffered byte stream. The remaining adapters belong
alongside the compatibility changes in
[PR 148](https://github.com/kirha-ai/opensas/pull/148).

1. **HTTP.** Stage the raw response in a temporary file beside the
   destination. Check the transfer and any declared length before
   renaming it into place. Keep redirect rules, headers and status
   reporting in the HTTP layer. A loopback server that disconnects
   early must leave an existing destination unchanged.
2. **ZIP.** Seek to the central directory, iterate entries in archive
   order and read only the requested member. Feed stored or deflated
   bytes through a bounded reader. Validate the full decoded length and
   CRC before publishing WORK, even when OBS= ends the parse early.
   Test a damaged final block after earlier records have spilled.
3. **Excel.** Reuse the ZIP reader for individual XML parts. Keep
   shared strings in a budgeted index that can spill. Check sheet and
   range selection, empty rows and types against the upstream fixtures.
4. **Encoding.** Apply byte order mark and encoding rules exactly
   once at the raw input boundary. Test a multibyte character split
   across transport buffers and verify LENGTH= and COLUMN= positions.

## When a step can switch execution paths

1. **Bind.** Read descriptors, resolve names and check expressions. DATA,
   SUMMARY, MEANS and SQL use the same input binding for native files
   and WORK. A reader can inspect file metadata at this stage.
2. **Admit.** The DATA executor prepares the output columns and their
   original names before the first SET or INPUT. A missing width, an empty output
   schema or a guessed type that an assignment might change can decline
   the plan here. A discard target needs no stored column widths.
3. **Run.** After acceptance, a read, allocation or write failure ends
   the plan. The ordinary interpreter cannot retry a consumed input or
   repeat a PUT. An operator can still make planned passes over a
   rewindable source, for example when grouping spills to disk.
4. **Publish.** Finish the staged rows before replacing a WORK member.
   An empty result still publishes its descriptor. A failed row pack
   discards the staged replacement, including previously spilled rows.
5. **Release.** The step releases scan buffers, queues and uncommitted
   outputs on every exit. A published WORK file belongs to the member.
   Each OPEN pins its member, including when TYPE= overrides the type
   for that handle. CLOSE releases that reader's row buffers.

### Concatenated SET

```sas
options memsize=256k;
data combined;
  length tag $7;
  physical=n;
  set left(in=a) o.right(in=b firstobs=2) left(in=c obs=1) end=last nobs=n;
  source=a+2*b+3*c;
run;
```

A single SET can list WORK and native members, including repeats.
The [planner](../src/main.zig) binds every descriptor before the
[executor](../src/exec.zig) compiles the program data vector (PDV).
The first definition fixes the character width, even for an empty
input. NOBS= counts every occurrence before WHERE and observation
limits. It is available before the read. Assignments and simple PUT
statements before SET also run on the final attempt to read past EOF.

The [adapter](../src/engine/stream_step.zig) scans one member at a time.
It restarts WHERE and the observation range for each occurrence. A row
carries its source position through lookahead so trailing empty inputs
do not hide END=. On a change of source, the executor resets the input
variables and updates IN= flags. A flag shared by several inputs is true
for any of them. RETAIN and LAG keep their state across the change.

Each distinct native input keeps its open handle and metadata until
completion. Only the active reader needs a page, decoded row and batch.
The number of open files and schema storage still grow with the input
list. With `OPENSAS_PLAN=1`, `scan=concat` reports the maximum input
column count and totals for rows, selections and batches. A later read
error discards staged output. BY with several inputs needs interleaving,
so strict mode declines it. See the [tests](engine-testing.md#concatenated-set-checks).

### Ordered match-merge

```sas
options memsize=256k;
data combined;
  merge left(in=a) o.right(in=b) end=done;
  by account descending period;
  if a and b;
run;
```

The [DATA step executor](../src/exec.zig) uses the same merge rules
for resident rows and [bounded reads](../src/engine/stream_step.zig).
Each input has its own cursor, including repeated mentions of one file.
WHERE and per-input FIRSTOBS= and OBS= run before matching. The next
BY key is the lowest pending tuple in the specified order. Character
keys use the width of the merged variable. The driver reads one row from
each matching input in statement order. Later reads overwrite common
columns, including missing values. A key present twice on the left and
three times on the right produces three iterations before subsetting.

The program data vector holds the last values for a shorter input until
the key changes. An assignment to a held column or IN= flag persists
until another read sets it or the next group clears it. FIRST. and LAST.
propagate from the first differing key component. END= marks the final
read across all inputs. A note at step end identifies repeated keys on
more than one input in the same group.

### Positional MERGE

```sas
options memsize=128k;
data paired;
  merge left(in=a) o.right(in=b) end=done;
  both = a and b;
run;
```

Without BY the same driver pairs the first qualifying row of each
input, then the second, and continues until every input is exhausted.
No sort is needed. WHERE, FIRSTOBS= and OBS= apply to each input before
pairing. Each iteration clears the input columns and IN= flags, then
loads one observation from each live input in statement order. A later
read can overwrite a shared column with a blank. An exhausted input
leaves its own columns missing and no longer overwrites shared columns.
END= marks the last pair, even when only one input has a row left.

### Memory and eligibility for both MERGE forms

With `OPENSAS_PLAN=1`, `scan=merge` reports aggregate input rows,
selected rows and batches before the output count. MEMSIZE covers the
simultaneously open batches, native pages, row scratch and staged writer.
The number and width of inputs affect memory needs. Duplicate-run length
does not require an additional buffer. Each native occurrence also needs
a file handle. Session descriptors, diagnostic logs and pre-existing
resident inputs remain separate from the operator budget.

Bounded execution requires one unconditional MERGE of named WORK or
native tables. With BY, every input must have the specified keys in
order. A missing key column, NOTSORTED or a backward key fails the
step before publication. Dataset options beyond IN=, FIRSTOBS= and OBS=
and multiple input statements remain outside this route. See the
[ordered](engine-testing.md#ordered-match-merge-checks) and
[positional](engine-testing.md#positional-merge-checks) checks.

### Ordered UPDATE

```sas
options memsize=128k;
data revised;
  update o.master(in=old) changes(in=hit) end=done;
  by account descending period;
  added = hit and not old;
run;
```

The [shared executor](../src/exec.zig) reads two ordered inputs, a master
and a transaction member. It uses the same independent cursors and BY
comparisons as MERGE. Each cursor holds one pending observation. WHERE
and the input limits apply separately before matching. Either member can
be WORK or an unloaded native file. They can also be different ranges of
the same member. The trace reports `scan=update` with the combined input
counts and the actual rows written.

A master with no changes passes through. A transaction key absent from
the master starts a new observation. For a matching key the driver loads
the first master once and applies each change in order. The DATA step
runs after **each transaction**. Assignments to input columns carry into
the next transaction, and the step checks for cancellation between reads.
The implicit write waits for the last transaction on that observation.
Explicit OUTPUT writes at its statement, so a program can capture every
intermediate value. Additional masters with the same key pass through
separately with a warning and `_ERROR_=1`.

For example, a transaction sets X to 7 and the next one supplies a plain
missing. With `x=x+100;` after UPDATE, X reaches 107 and then 207. Only
207 is written automatically. FIRST. and LAST. reflect the ordered reads
at each BY level. END= marks the final read across both members.

| Transaction value | Default MISSINGCHECK | NOMISSINGCHECK |
| --- | --- | --- |
| Plain numeric missing or blank character value | Keep the current value | Replace with missing |
| Numeric `._` or character `_` followed only by padding | Clear to plain missing or blank | Keep the literal replacement |
| Numeric `.A` through `.Z` | Store the special missing code | Store the special missing code |
| Other values | Replace the current value | Replace the current value |

A bare PUT before the read establishes an undeclared variable as
numeric. Declare a character field before referencing it there, for
example with `length tag $8;`.

The bounded route requires one unconditional UPDATE with two named
members. Supported input options are IN=, FIRSTOBS= and OBS=. BY is
required, each key must exist on both inputs, and NOTSORTED is invalid.
A backward key, read failure, cancellation or insufficient memory aborts
the staged result. This DATA step produces a new table. SQL UPDATE and
in-place MODIFY have separate execution rules.
See the [SAS and resource checks](engine-testing.md#ordered-update-checks).

### Direct SET access

Declare an index on a DATA output, then supply its key columns in the
program data vector before the lookup. Here the first two reads retrieve
20 and 21. The third read exhausts the key and the fourth restarts it.

```sas
data prices(index=(id));
  id=2; price=20; output;
  price=21; output;
run;
options memsize=256k;
data _null_;
  do i=1 to 4;
    id=2;
    restart=(i=4);
    set prices key=id keyreset=restart;
    if _iorc_=0 then put price;
    else _error_=0;
  end;
  stop;
run;
data _null_;
  do p=n to 1 by -1;
    set prices point=p nobs=n;
    put p price;
  end;
  stop;
run;
```

- `POINT=` counts physical observations from one across the named
  sources. FIRSTOBS= and OBS= do not renumber them. A WORK file uses a
  fixed-width positional read. Native files reuse the current page and
  seek by the page layout learned during metadata inspection. On an
  irregular layout the reader skips whole pages by their row counts.
  Invalid positions set `_ERROR_` and preserve the previous input flag.
- `KEY=` uses one member and a simple or composite index, for example
  `index=(id pair=(region id))`. WORK retains the definition in the
  descriptor. For a permanent member keep the OpenSAS `.labels` file
  beside the data. Each bounded step builds the ordered SQL join index
  on its first probe. The index spills when needed. Ordinary execution
  and WebAssembly sort row positions over the resident table.
- Unchanged keys advance in input order. A changed key, nonzero
  `KEYRESET=` or `/ UNIQUE` starts a new search. The reset flag returns
  to zero after each attempt. A miss leaves the last payload available,
  clears IN= and sets `_IORC_=1230015` and `_ERROR_=1`. Check the status
  before using the payload. `/ UNIQUE` controls lookup position only.
- A preceding sequential SET can drive one direct SET, including a
  conditional lookup. Each input has an independent reader even if the
  same member occurs twice. Without a driver, include STOP and explicitly
  OUTPUT rows for POINT=. A direct loop without a driver needs a final
  STOP for bounded execution. A failed read does not indicate normal
  sequential EOF. The interpreter guards against endlessly rereading
  the same position across implicit passes.
- Bounded direct reads exclude BY, WHERE, multiple lookup statements
  and END= on the lookup. For KEY= the only supported input option is
  IN=. A missing named index is an error. OpenSAS does not import SAS
  index files, create indexes through PROC DATASETS or SQL, enforce
  unique constraints, or implement MODIFY KEY=.

With `OPENSAS_PLAN=1`, look for `scan=point` or `scan=key` and the
`OPENSAS_DIRECT` probe count, hits and index bytes written. See the
[direct SET checks](engine-testing.md#direct-set-checks).

### Multiple DATA outputs

One DATA program can route each observation to several WORK and permanent
tables in a single pass. Each destination has its own columns, filter and
writer. For example, the following step writes all three IDs to `audit`,
two observations to `large` and a zero-row table named `missing`.

```sas
options memsize=128k;
data audit(keep=id x) large(keep=id x rename=(x=amount)) missing(keep=id);
  do id=1 to 3;
    x=10*id;
    output audit;
    if x>=20 then output large;
    if x=. then output missing;
  end;
run;
```

- Each OUTPUT saves the current values immediately. A subsequent assignment,
  DELETE or STOP leaves earlier writes intact. Repeating a name writes
  another copy. An unqualified OUTPUT writes to every destination.
- Any explicit OUTPUT disables automatic output for the whole step.
  Without one, the executor writes to all destinations at the usual
  automatic output point. It checks even unreachable OUTPUT names against
  the DATA statement. `work.a` and `a` refer to the same WORK member.
- Statement-level KEEP, DROP and RENAME affect all descriptors. Each
  destination then applies its own options. For example,
  `rename=(x=amount) where=(amount>15)` tests the renamed column.
  SYSLAST and SYSNOBS describe the final declared table, even when empty.

The bounded plan accepts supported sequential and direct SET, MERGE,
UPDATE, external INPUT, simple inline cards and fixed-width generated
rows. The same executor handles IF, SELECT, loops and OUTPUT. All
destinations must qualify before processing starts. Each WORK buffer
can spill independently. The tables share the remaining space for
unpacking resident rows. Native writers share one scratch row. Session
descriptors and the source program, including inline cards, remain in RAM.
Explicit encryption options and unsupported expressions or inputs keep
the step on the ordinary path. Strict mode rejects such a step.

The engine prepares all results before replacing any target. A failure
during reading or staging discards the pending results. For permanent
tables it keeps the old data, labels and CSV files until all installations
succeed. On a reported failure it restores changes in reverse order
before returning the error. If the filesystem refuses restoration, the
engine reports that separately and retains the affected backup. Concurrent
readers can see intermediate changes. A process crash can interrupt the
replacement. WORK catalog updates occur after permanent publication.

With `OPENSAS_PLAN=1`, look for `sink=multiple` and an `OPENSAS_OUTPUT`
line per destination with its row and column counts. See the
[multiple DATA output checks](engine-testing.md#multiple-data-output-checks).

### DATA arrays and loops

An array over named variables reads and updates the current observation.
A `_TEMPORARY_` array carries its values into subsequent observations.
This example produces running totals of 3, 7 and 16. Both accumulators
survive input batch changes and neither becomes an output column.

```sas
data readings;
input x1 x2;
datalines;
1 2
4 .
3 6
;
run;
options memsize=256k;
data totals(keep=total);
  set readings;
  array x[*] x1-x2;
  array acc[0:1] _temporary_ (0 0);
  do i=1 to dim(x);
    acc[i-1]=sum(acc[i-1],x[i]);
  end;
  total=sum(of acc[*]);
run;
data _null_; set totals; put total; run;
```

The ordered executor handles numeric and character elements, signed
lower bounds, multidimensional indexing and the existing DO forms.
It checks each dimension before computing the element position. An
invalid index stops the step and discards staged output. A DO loop can
generate rows or update each row after the input driver advances.
Temporary elements stay out of special variable lists, `PUT _ALL_` and
output descriptors. Giving even one initial value retains the entire
array, with a warning when fewer values than elements were provided.

Input and output tables can exceed RAM. The expanded program, array
elements, live character values and current buffers must fit the step
budget. A loop reuses expression storage while preserving live values.
Source text, session metadata and diagnostics can use additional memory.
A fixed array that is too large for MEMSIZE fails before consuming a
one-shot input. Array elements themselves do not spill.

The same expression and input restrictions apply as for other ordered
steps. INPUT can target an element using a preceding field as its index.
Independent INPUT statements still require ordinary execution. For multidimensional
arrays or explicit non-unit lower bounds, use a constant dimension number
in DIM, LBOUND and HBOUND. DO OVER requires a one-dimensional declaration
with explicit nonnegative bounds. See the [array checks](engine-testing.md#data-array-checks).

### Observation limits and ODS

`FIRSTOBS=2 OBS=4` reads the second through fourth matching observations.
[The range](../src/io.zig) is inclusive. An input option replaces only the
corresponding session default. In a SET step the WHERE expression runs
first, followed by the range, BY lookahead and the step body. A subsetting
IF therefore sees the limited stream. NOBS= still describes the source.
INFILE counts physical records and honors an explicit FIRSTOBS=1.

Eligible single-input SQL counts WHERE matches before grouping, HAVING,
ordering or DISTINCT. The count restarts on a replay. Plain SORT and
silent NWAY SUMMARY or MEANS limit their input before ordering or
excluding observations with missing CLASS values. SET, single-source
FROM and NWAY DATA= can take simple OBS= and FIRSTOBS= lists. SORT also
allows its existing input projections. The batch reader may prefetch
the rest of the last batch. OBS=0 needs no input batch and still permits
an empty table with a descriptor.

With MEMSIZE set, `OPENSAS_PLAN=1` reports `op` and `reason` on a refusal.
The ordinary route can load the full input. `OPENSAS_REQUIRE_ENGINE=1`
rejects the step before ordinary loading or publication.

| Reason | Boundary |
| --- | --- |
| `firstobs_max` | Identifying the final match needs a count before selection. |
| `observation_limits_join`, `observation_limits_subquery`, `observation_limits_set` | The plan has multiple input scopes with active limits. |
| `set_options`, `sql_input_options`, `summary_options`, `sort_input_options` | The input options exceed that plan's supported list. |
| `sort_where`, `summary_where` | The procedure needs a WHERE statement evaluated before the range. |
| `resident_sort` | A resident WORK member goes through ordinary dispatch to the in-memory sort. |
| `ods_output`, `ods_trace` | Capture outside the single Summary request below, or tracing that needs ordinary object metadata. |
| `ods_summary_syntax` | The procedure has other statements, options or statistics, or does not produce a printed Summary object. |
| `ods_summary_schema` | The request needs ordinary variable resolution, such as a formatted CLASS key. |
| `ods_filtered_statements` | Several SQL statements share one filtered listing scope. |

One-use ODS SELECT and EXCLUDE lists expire after a procedure, even
when the procedure writes only a table. PERSIST and EXCLUDE ALL
remain active until changed. A DATA step does not consume a pending
procedure request. See [the checks](engine-testing.md#session-settings).

### Saving a Summary table

This example prints a report and saves the same statistics in a table.
The input is ordered by year. Each year and region has one output row.
The columns include year, region, NObs, amount_N, amount_Mean, amount_Median
and amount_P95.

```sas
ods output Summary=work.totals;
proc means data=work.sales n mean median p95;
  by year;
  class region;
  var amount;
  weight exposure;
run;
ods output close;
```

MEANS produces this object by default. For SUMMARY, request PRINT.
NOPRINT suppresses object creation. ODS SELECT and EXCLUDE control the
listing independently of capture. Use ODS EXCLUDE ALL only when the report
should be hidden. Restore it with ODS EXCLUDE NONE. An empty input or an
absent object leaves an existing target intact and produces a warning.

With MEMSIZE set, [the plan](../src/ods_plan.zig) accepts a visible report
with or without a single Summary destination. It needs an explicit DATA=
source, simple row limits and numeric analysis variables. BY supports
DESCENDING and NOTSORTED. Plain CLASS keys can use MISSING, NONOBS and NWAY.
WEIGHT, EXCLNPWGT, FREQ and VARDEF apply to each group. Frequency counts
contribute directly without creating duplicate rows.

The default statistics and explicit N, NMISS, SUM, MEAN, STD, MIN, MAX,
VAR, STDERR, RANGE, SUMWGT, CSS, USS, CV, T, PROBT, LCLM and UCLM are
eligible. Fixed percentiles P1, P5, P10, P20, P25, P30, P40, P50, P60,
P70, P75, P80, P90, P95 and P99 use the default empirical definition.
Q1, MEDIAN, Q3 and QRANGE use the same ranks. MAXDEC affects display.

Overall moments use one [accumulator](../src/stat/stat_aggregate.zig)
per variable. Grouped moments use the [shared reducer](../src/engine/aggregate.zig)
with sorted replay when the hash table fills. Percentiles use an external
ordering by group, variable and value. A reusable scratch file holds the
current distribution when its distinct values exceed the buffer.
Only positive weights contribute to the ranks.

The [listing writer](../src/ods_report.zig) measures each BY group's
column widths on the reduced rows and replays one panel at a time.
It can stage long reports on disk before delivery. A capture writes the
[typed rows](../src/stat/ods_summary.zig) to WORK or a staged native
member. OPENSAS_PLAN reports `op=ods` for capture or `op=report` for
the listing alone, plus the grouping strategy.

WHERE statements, formatted CLASS keys, WAYS, custom CLASS order, TRACE
and simultaneous OUTPUT OUT= and ODS capture still use ordinary execution.
This can load the entire input. Use `OPENSAS_REQUIRE_ENGINE=1` with MEMSIZE
to refuse unsupported combinations before loading. See the
[reference and replay checks](engine-testing.md#summary-capture).

### Storage failure handling

A native [stream writer](../src/sas7bdat.zig) seals its private file after
writing the last page, patching the row counts and syncing the file. The
[output target](../src/engine/output.zig) owns that file until the library
is ready to publish it. A failure during a write or finish makes the writer
unusable. Only cleanup is safe. A short page read leaves the reader at the
same page so it cannot skip observations.

For unencrypted directory members, the ordinary writer and the streaming
plans share [companion file handling](../src/engine/member_files.zig).
They stage any CSV and label files before publication. An ordinary write
includes a CSV. A streamed write retires any previous CSV. Both remove
obsolete labels. Existing companions move to private names in the same
directory without copying their data. The writer installs the companions
and publishes the native file last. On a reported failure before or during
that final rename, it restores the old companions in reverse order and
removes any newly installed ones. Readers already holding the old native
file can continue to use it.

Each rename covers one file. A concurrent open during publication could
see a mixture of versions. A process crash or a second fault during rollback
requires separate recovery. A failed restore leaves its backup for recovery.
Failure to delete a backup after a successful commit is reported separately.

A [WORK spool](../src/engine/work.zig) reuses the write buffer for reads.
An unfinished disk tail must be flushed before reading, and a failed flush
blocks further writes, reads and installation. A short read while converting
a WORK file into rows leaves its original descriptor and file intact.
See the [storage fault tests](engine-testing.md#storage-fault-tests).

### Query cancellation

On macOS and Linux, press Ctrl-C once during CLI execution. The signal
handler only sets an atomic flag. At the next checkpoint execution
unwinds, reports `Execution cancelled by user.` and exits with code 1.
The interpreter stops the rest of that submission, including queued
steps and macro iterations, even with NOSYNTAXCHECK. A request during
a blocking read can wait for the read to return. An in-memory sort can
finish its current block first. A second interrupt can terminate the
process immediately and bypass cleanup. The CLI respects an inherited
ignored SIGINT. Other targets keep their existing signal handling.

An embedding application can bind a [cancellation token](../src/engine/cancel.zig)
on the execution thread. Keep it alive until the work and all requesting
threads have finished. Restore the previous binding when leaving the scope.
Use a fresh token for each submission.

```zig
var token = sas.engine.cancel.Token{};
const previous = sas.engine.cancel.bind(&token);
defer _ = sas.engine.cancel.bind(previous);
// Another thread can call token.request() while this thread runs the query.
```

The low-level result is `error.QueryCanceled`. Operators check it during
scans, run generation, merge, WORK writes, SQL index construction and
lookups, and fitted-model serialization and restore. The owner releases
the same buffers, private files and descriptors it releases on an I/O
failure. The interpreter never retries the interrupted query through
another execution path.

The last safe stop for a staged write is before installing its WORK
descriptor, publishing the SQL listing, replacing the model or starting
the companion and native file renames. Once publication starts it must
finish or perform its normal rollback. A later interrupt can stop the
next step. It cannot undo an already published member or retract text
already delivered to a pipe. Ordinary directory outputs still waiting
for end-of-program writeback are discarded on cancellation. This is
cooperative cleanup within one process. It provides no recovery from a
crash or forced termination.

`RUN CANCEL;` in SAS source skips a pending step and allows subsequent
steps to run. DATA preserves an existing target and creates no new one.
For the tested SORT, SUMMARY and MEANS cases, explicit OUT= preserves
an existing member and a new WORK target has an empty descriptor.
The native writer cannot persist an empty zero-column descriptor.
SQL statements already submitted still execute. See the
[SAS 9.4 checks](engine-testing.md#cancellation-and-recovery) for scope.

### Metadata round trips

A dataset carries its column attributes and a separate description of its
sort order. The [ordinary and streaming SORT paths](../src/main.zig) both
record the BY keys before applying output options. The [option handler](../src/io.zig)
renames surviving keys and stops at the first removed key. For example,
after sorting by `grp descending id`, dropping `id` leaves `grp`. Dropping
`grp` leaves no guaranteed order. Removing a key clears the duplicate
flags. Comparisons still use the full BY list. SAS records at most 127
ranks in the descriptor.

| Operation | Attributes visible after the operation |
| --- | --- |
| SORT to WORK or native | Member and column labels, formats, informats, declared widths, surviving keys and duplicate options |
| Simple SQL projection | Selected column attributes and the leading key sequence under the new names. The new table starts without a member label. |
| DATA step SET | Column attributes. The new table starts without the source label or sort order. |
| XPORT V5 | Member and column labels of up to 40 bytes, column attributes and physical field widths. The format carries no sort order or encoding tag. |

[Native x64 files](../src/sas7bdat.zig) carry the ordered key ranks in
the column names subheader. The reader checks that the ranks form one
complete sequence of the declared size. A missing or duplicate rank
invalidates the sort record. Reading an older 32-bit sort record remains
outside this check. The native encoding byte survives a direct file round
trip. New tables use the UTF-8 session default. `ATTRC` names UTF-8, Latin-1
and Windows Latin-1. Other native encoding IDs have no display string yet.
This handles metadata only. Character data in a different encoding still
needs conversion before use in the UTF-8 session.

The [V5 reader and writer](../src/xport.zig) distinguish physical IBM
floating-point bytes, the width reported by SAS on an IEEE host and the
engine's eight-byte numeric buffer. A four-byte V5 field occupies four
bytes on disk and reports five when opened. SORT can stream a V5 member
from a directory. PROC COPY to a transport file still uses the ordinary
writer. See the [SAS checks](engine-testing.md#metadata-round-trips).

### Wide rows and schemas

[Scans](../src/engine/batch.zig) charge the column buffers and strides once
per projected column. Each row needs its projected bytes and a selection
index. A disk WORK scan also reads the full packed record. A batch normally
uses up to one eighth of the remaining operator budget. When a single row
needs more, the scan can still take one row if it fits. A caller that
supplies a short destination can retry without losing the pending row.

[WORK](../src/engine/work.zig) packs output directly into the staging
buffer. A small packed table can expand substantially when converted to
individual values. The writer estimates that space, including temporary
cells, and keeps the table on disk if the estimate exceeds its allowance.
A disk-backed [sort](../src/engine/order.zig) can also use packed runs
when keeping blocks for each column would exceed its workspace.

For eligible INFILE steps, the engine reserves output name references,
initial expression space and the fixed row buffers before opening the
input. An impossible layout leaves a one-shot input unread. Actual values
can require more expression space later. On failure the diagnostic names
the iteration and the staged result is discarded. A consumed input cannot
be rewound automatically. MEMSIZE covers operator allocations. Existing
resident data, compiled descriptors and process overhead have separate costs.

The [native writer](../src/sas7bdat.zig) stores column attributes in a
single subheader with a 16-bit length. Its 28 fixed bytes and 16 bytes per
column allow at most 4,094 columns. Page size and metadata text can impose
lower limits. This restriction belongs to the current OpenSAS writer.
See the [width checks](engine-testing.md#wide-row-and-schema-checks)
for the separate SAS character limit and measured operator boundaries.

### Input admission and replay

The [batch scan](../src/engine/batch.zig) validates projections, selection indexes,
packed layouts and size arithmetic before allocating the batch. It reserves
the batch before changing a file reader's projection or position. Descriptor
reads may happen earlier. The checks below refer to observation reads.

| Input | Admission and first observation | Replay |
| --- | --- | --- |
| Resident table | Check the backing kind, column indexes and types. The first pull copies cells from the existing rows. | Reset row index. Actual character values still have to fit at execution. |
| SAS7BDAT | Bind the descriptor, including any supported native compression. Allocate projection scratch before switching columns. The first pull decodes a row. | Reset page and observation state. |
| XPORT | The SORT adapter binds the member and checks widths. The first pull decodes a transport record. Padding determines EOF. | Reset to the observation start. |
| File-backed WORK | Require a live file and packed offsets matching the descriptor. Reserve a full-width read buffer. The first pull issues a positional read. | Restart at byte zero, independent of other cursors. |
| Staged SQL | Finish the child privately. Validate offsets, stride and whole records before reading the sealed buffer. A spilled child uses the WORK route. | Reset row index. No user table is published for the child. |
| External text | Check the supported INPUT shape, declared output and assignment types. Reserve reader and record buffers before opening the path. The first INPUT can skip records for FIRSTOBS. | One pass. A failure after admission ends the step. |
| FILENAME ZIP | Unsupported device. The declaration fails before the archive is opened. D13 covers stored and deflated members. | No reader yet. |

For admitted producers the first visible table is the installed WORK
descriptor or the completed native file. Private files may exist earlier.
Discard steps publish no table. PUT and listing output have separate
lifetimes, described under [CLI output](#cli-output). The [refusal checks](../scripts/check_resources.py)
read a preloaded pipe after failure and reopen the previous destination.
They also cover ordinary interpreter fallback on a regular file.

The [scalar rules](../src/engine/expression_rules.zig) distinguish ordered
DATA code, WHERE, RETAIN initialization, SQL rows and grouped SQL expressions.
LAG and DIF run only in ordered DATA code. Each occurrence keeps its own
queue and advances only if that call executes. A character SQL scalar needs
a character first argument. SQL binds CASE and aggregate syntax separately.
An unlisted scalar stays on the ordinary path.

### Requiring the shared engine

For tests or large jobs, set `OPENSAS_REQUIRE_ENGINE=1` in the CLI
environment. While a finite MEMSIZE is active, the CLI rejects a DATA or
PROC step that would need the ordinary dispatcher. The log names the
reason, such as `output_schema` or `unsupported_procedure`. By default
eligible steps stream and other steps can still run in the interpreter.

```sh
OPENSAS_REQUIRE_ENGINE=1 OPENSAS_PLAN=1 zig-out/bin/opensas example.sas
```

Create small input fixtures before setting MEMSIZE, as in the example
below. Use `options memsize=max;` before an ordinary reporting step
such as PRINT. The switch checks the execution route. MEMSIZE covers
operator allocations, while the process also holds metadata, session
state and any buffered log or listing.

## Try it

Use a directory library for the output. This example uses a small
in-memory WORK source. An unloaded native input in a directory library
uses the same plan and reads one page at a time.

```sas
libname result '.';
data sample;
  length region $8;
  region='West'; amount=10; output;
  region='East'; amount=7;  output;
  region='West'; amount=.;  output;
  region='West'; amount=15; output;
run;

options memsize=2m;
proc summary data=sample nway;
  class region;
  var amount;
  output out=result.totals n=observed sum=total
         min=lowest max=highest mean=average nmiss=absent;
run;
```

Replacing `proc summary` with `proc means noprint` requests the same
calculation. East has one row with a total of 7. West has three observations,
two measures, a total of 25 and an average of 12.5.

## Session WORK storage

In the native CLI, set MEMSIZE before creating a table to enable automatic
storage for supported outputs. Without a limit the existing in-memory
behaviour is unchanged. A one-level name and its WORK-qualified name
refer to the same table.

```sas
options memsize=256k;
data work.sales;
  length region $8;
  do id=1 to 10000;
    region='East';
    if mod(id,2)=0 then region='West';
    amount=mod(id,100);
    output;
  end;
run;
proc sort data=sales; by region; run;
proc summary data=work.sales nway;
  class region;
  var amount;
  output out=totals n=observed sum=total mean=avg;
run;
data _null_; set totals; put region observed total avg; run;
```

The first two steps each write 240,000 bytes of WORK observations. The
two totals stay in memory. East sums to 250,000 and West to 245,000.

- `src/engine/output.zig` routes packed rows to the native writer or
  `src/engine/work.zig`. Each WORK output reserves up to one eighth of the
  remaining step budget, capped at 256 KiB, rounded down to complete rows
  with a minimum of one row that must fit. During staging the first
  observation beyond that buffer starts a file and further writes reuse
  the buffer. At installation even a short table can go to disk if its
  [expanded cells](#wide-rows-and-schemas) would exceed the allowance.
  The descriptor, including names, lengths and formats, stays in RAM.
- Supported producers include sequential, concatenated and direct SET,
  both MERGE forms, ordered UPDATE, external INPUT, eligible SORT and the
  grouped plans below. A single simple WORK output generated by DO loops
  or input cards can also use the same storage when the schema has fixed
  widths. That interpreter path budgets the output buffer only.
  [Multiple DATA outputs](#multiple-data-outputs) can mix memory WORK,
  disk WORK and native tables. Undefined character widths, complex input
  options and explicit WORK libref assignments can keep a job on the
  ordinary path.
- The engine scans a WORK file in batches. OPEN cursors use independent
  positional reads. CONTENTS can read counts and column information from
  the descriptor. Consumers requiring an ordinary observation list can
  load the whole table into memory. Small resident tables, loaded tables,
  cursor buffers and session state can accumulate across steps. MEMSIZE
  limits tracked allocations per operation. It does not cap total RSS or
  disk use. Each live disk table holds an open file handle.
- Use `--work-dir` with an existing directory to choose where WORK and
  sort runs go. An unusable explicit directory causes a disk write to fail.
  Otherwise the engine uses the temporary directory policy described in
  [Out-of-core SORT](out-of-core-sort.md). Internal files use fixed-width
  records and are unlinked before data is written. They are private to
  the session. Save any permanent results to a directory library.
- DATA checks a WORK output against active readers before running its
  body. A handle created by OPEN inside a DATA step expires at RUN.
  Saving the number with CALL SYMPUTX does not extend its lifetime.
  A handle opened through %SYSFUNC belongs to the macro session and
  can prevent a later DATA step from replacing the table until CLOSE.
  Each scope can independently issue ID 1 and reuse a closed slot.
- Internal catalog replacement and eviction pin the exact old descriptor
  while a reader still uses it. A staged replacement and its predecessor
  can both occupy disk. At a safe step boundary the library can release
  an unpinned retired file. Session teardown closes remaining files.
  This lifetime guarantee does not imply SAS locking parity for PROC
  DELETE, rename, in-place mutations or permanent libraries.

Use `OPENSAS_PLAN=1` to inspect storage. `OPENSAS_WORK` reports
`storage=memory` or `storage=disk`, row count, width and bytes written
for the member. `storage=materialized` indicates a full load for an
ordinary consumer. The plan uses `scan=work` for a disk-backed table and
`scan=memory` for a resident one. SORT spill traffic is counted separately.

```sh
python3 -B scripts/bench_work.py --rows 100 --mib 2
python3 -B scripts/bench_work.py --rows 100000 --mib 2
```

The verifier reads both permanent results independently, checks every
sorted row and group, and checks that the private directory still
contains only the original unrelated file.

## Saving permanent tables

Directory LIBNAME references use the same case-insensitive member lookup
for the ordinary interpreter, OPEN, EXIST and the native engine. New
files use a lowercase member name. Existing files keep their spelling.
For example, `lib.SALES` reads an existing `Sales.sas7bdat`. If both
`Sales.sas7bdat` and `sales.sas7bdat` exist, resolve the ambiguity before
reading or replacing that table. Explicit single-file librefs keep the
path supplied by the user.

Ordinary library writes run at session end. SQL INSERT, UPDATE, DELETE
and ALTER mark a loaded table for saving when they change rows or columns.
An UPDATE matching no rows leaves the original files alone. A read-only
library rejects those statements.

### Replacing a permanent table

With MEMSIZE set, eligible DATA steps, SORT, MEANS, SUMMARY and SQL
CREATE TABLE can publish into an existing plain SAS7BDAT member in a
directory library. Before consuming input, the engine checks ownership,
writability and the old member's native layout. The metadata scan reads
the pages under the operator budget and checks row capacity without
decoding every observation. In-place SORT reuses its input check.

An active macro OPEN locks the member for output through every libref
bound to the same directory. The DATA step and named procedure outputs
check this before reading input, including on the ordinary path.
Close all the handles before replacing the table. See the [SAS 9.4
comparison](engine-testing.md#live-sas-comparison-for-open-permanent-members).

A read-only copy loaded earlier can be evicted. A table with pending
session changes stays on the ordinary path. The engine checks other
librefs bound to the same directory too. An encrypted, indexed, damaged
or read-only member is ineligible for this replacement. XPORT stays on
the transport path. SQL retains its restrictions on reading the target
in the same statement and on existing WORK outputs.

The engine records physical names, file identities, sizes, modification
and status-change times and permissions for the data, CSV and labels.
After staging, it resolves the member again. A changed destination stops
publication. A new table still requires an exclusive final link. The
native temporary file uses the old permission bits subject to the process
umask. Internal file readers can finish on the original file. After a successful
publish the engine invalidates clean cached copies under each matching
libref, so new readers see the new columns, rows and labels.

This detects changes during execution. Another writer can still race
between the last check and a rename. Serialize writers to the same
member. See [storage failure handling](#storage-failure-handling) for
companion rollback and [replacement tests](engine-testing.md#permanent-table-replacement)
for the limits of the reader checks.

## Streaming SELECT, WHERE and joins

With MEMSIZE set, the native CLI can stream CREATE TABLE AS SELECT
into a new WORK table or a plain native member. A plain PROC SQL can also contain
several such statements and standalone SELECT listings. Use WORK inputs or
unloaded native SAS7BDAT files. With the sample above, this selects two
West observations and then finds the two observations that were left out.

```sas
options memsize=2m;
proc sql;
  create table chosen as
  select region, amount, amount * 2 as doubled
  from sample where amount between 10 and 15;
quit;

proc sql;
  create table excluded as
  select a.region, a.amount
  from sample a left join chosen b
  on a.region = b.region and a.amount = b.amount
  where b.doubled is null;
quit;
```

The scan reads the columns needed for the output, filter, joins and ordering.
It passes qualifying rows directly to the writer or the shared sorter. An
empty result keeps its columns. The step sets SQLOBS and SQLRC. Columns,
aliases, stars with unique output names, arithmetic and simple functions
such as UPCASE and STRIP are supported. Filters can combine comparisons,
IN, BETWEEN, LIKE and IS MISSING.

INNER, LEFT, RIGHT and FULL joins accept one or more equalities between
same-type columns from opposite sides, joined by AND. ON establishes
matches before WHERE filters the result. Duplicate keys produce all
matching pairs. Character keys compare with blank padding and special
numeric missing values retain their distinct ranks.

Each additional JOIN can refer to any earlier input. The engine streams
the first input and can use a sorted lookup index for each right input.
A mixed ON predicate can use a leading equality for INNER or LEFT
joins. Other predicates and cross joins can replay the right input.
Matches flow directly into the next join. An unmatched RIGHT or FULL
row gets missing values for the earlier tables and continues through
all later joins. WHERE runs on the complete result of the chain.

The engine checks order and column layout before reusing a disk WORK
file as an index. A projection of its leading columns is sufficient.
Otherwise it buffers a sorted projection and spills when needed. A sparse
directory narrows each lookup. RIGHT and FULL joins track matches in a
bitmap that can spill and rescan the right input to emit unmatched rows.
Every active index needs some buffer space, so a longer chain or wider
keys may require a larger MEMSIZE.

### Reusing projected inputs

Within a single SQL statement, two sibling queries that select the same
source columns in the same order can read one completed result. This
includes inline views, fixed set arms and simple subqueries. Aliases can
differ. Each consumer retains its own output descriptor. For example,
`select id,tag from t union all select id,tag from t` reads the source
once and emits both copies through independent row cursors.

[Binding](../src/main.zig) compares the two inputs while both are live.
[The plan](../src/sql_plan.zig) requires the same WORK object or the
same native member name with matching open file metadata, including
inode, size, timestamps and row count. Only direct column references
qualify. Filters, expressions, grouping, ordering, DISTINCT, parameters,
nested children and joins inside the candidate projection prevent this
reuse. The engine makes no cross-statement cache or snapshot guarantee
against concurrent external file changes.

Right sides of joins can independently reuse a sorted index over the
same source, projected column positions and key prefix. Two probes over
the same sealed result can also share an index with the same key count.
[Each reader](../src/engine/join.zig) borrows immutable records and
the sparse directory. It has a private position and, for disk input,
a private buffer charged to the operator budget. The buffer holds up
to four pages so opposite ends of a range can stay available together.
Each join applies its own conditions and tracks its own unmatched rows.
The owner releases the file after readers finish or unwind.

In the trace, `projections` counts child results staged for the statement,
`reused_projections` counts skipped sibling builds and `reused_indexes`
counts shared lookup readers. These differ from `reused_work`, which
reports borrowing an already ordered WORK member. See the
[replay and byte measurements](engine-testing.md#projected-input-reuse).

## ORDER BY and DISTINCT

This example uses the three WORK tables above. It returns the two selected
West amounts in descending order, followed by East with a missing amount.

```sas
proc sql;
  create table ranked as
  select distinct a.region, b.doubled
  from sample a
  left join chosen b on a.region=b.region and a.amount=b.amount
  left join excluded c on a.region=c.region and a.amount=c.amount
  where b.doubled is not missing or c.region='East'
  order by 1 desc, doubled desc;
quit;
```

ORDER BY supports mixed directions, aliases, qualified names, one-based
positions, source columns outside SELECT and supported scalar expressions.
The result sorter consumes filtered rows directly. A small result stays
in memory. Larger results use the same external merge sort as PROC SORT.

Without DISTINCT, ties keep their incoming order. With DISTINCT, the
engine appends remaining selected columns as ascending keys and removes
adjacent duplicates during the final merge. With no ORDER BY it compares
all selected columns from left to right.

A hidden sort value participates in DISTINCT even though the writer omits
it. For example, if three rows have the same region and different amounts,
`select distinct region from sample order by amount` can return that region
three times. SAS 9.4 M9 warns about this. Both native execution paths
preserve the rows and issue the warning under default collation.

The trace reports `joins`, total right rows and aggregate index I/O.
`kind`, `right`, `keys` and `right_columns` describe the first join.
`reused_work` indicates that at least one index borrowed a WORK file.
`order_keys` counts requested terms, `order_runs` and `order_write` measure
the result sort, and `duplicates` counts rows it removed. These counters
exclude writes to the final table.

An equality join can narrow the candidates before evaluating the rest of
ON. CROSS joins and general predicates can also stream by rewinding the
right scan for each left row. For outer joins, matching happens before
WHERE and before filling unmatched columns with missing values. A paged
bitmap tracks matching right rows for RIGHT and FULL joins.

## Grouped PROC SQL

With MEMSIZE set, the CLI can execute grouped queries directly
from an unloaded native member or WORK. For example, after creating the
sample above, this uses the same scan, hash table and spill code as SUMMARY.

```sas
proc sql;
  create table by_region as
  select region, count(*) as rows_seen, count(amount) as observed,
         sum(amount) as total, avg(amount) as average
  from sample
  group by region
  order by region;
quit;
```

The same plan can group the output of a join chain. Using `sample` and
`chosen` above, West has two qualifying rows, two matches and a total of
25. East passes WHERE but fails HAVING.

```sas
proc sql;
  create table qualifying as
  select a.region, count(*) as rows_seen, count(b.doubled) as matched,
         sum(a.amount) as total
  from sample a left join chosen b
  on a.region=b.region and a.amount=b.amount
  where a.amount is not missing
  group by a.region
  having calculated total>=20 and count(b.doubled)>0
  order by total desc;
quit;
```

- `src/sql_plan.zig` streams the join result through WHERE. Only qualifying
  rows contribute to summaries. If grouping needs a second scan, it reuses
  the join indexes and resets the match state for outer joins.
- `src/sql_group.zig` binds one or more unformatted keys, including supported
  scalar expressions and positional references. Missing keys form groups.
  SELECT may project keys and summaries in any order. COUNT(*) counts rows.
  COUNT(column), N and FREQ count nonmissing values. NMISS counts missing
  values. SUM, MIN, MAX, AVG and MEAN accept numeric measures, including
  arithmetic expressions. Repeated statistics share the same measure.
- HAVING sees completed groups. It can use keys, CALCULATED aliases and
  summaries that do not appear in SELECT. Only selected columns are
  published. SQLOBS counts the final rows and SQLRC reports status.
- Ordering by a prefix of the group keys can use grouping order directly,
  including descending keys. DISTINCT or other supported ORDER BY terms
  (selected columns, aliases or positions) send surviving groups through
  the shared sorter. A small intermediate result stays in memory.

## Nested queries, distinct counts and remerging

The CLI requires MEMSIZE. The same [target rules](#replacing-a-permanent-table) apply. This example keeps the largest qualifying amount in each region.
All ties survive. The count on each retained row includes every different
nonmissing amount in the region that passed WHERE.

```sas
options memsize=256k;
proc sql;
  create table leaders as
  select a.region, a.amount, count(distinct a.amount) as amounts
  from sample a
  where exists (select 1 from chosen b where b.region=a.region)
  group by a.region
  having a.amount=max(a.amount)
  order by 1,2;
quit;
```

- The engine binds every query block before executing the first child.
  Inline views in FROM and JOIN use the same operators as the outer query.
  A small result stays in a packed buffer. Larger results spill to private
  WORK files. Each block shares the statement's memory allowance.
- In WHERE, SELECT and HAVING, a scalar subquery returns a value, missing
  for no rows, or an error for multiple rows. EXISTS checks presence.
  IN accepts an expression against a single-column result. Both support
  negation. ANY and SOME need one match, ALL needs no counterexample.
  For an empty child, ALL is true and ANY is false.
- A simple correlation such as `b.region=a.region` becomes an indexed
  lookup. A correlated scalar summary can group the inner input by the
  lookup keys once. A missing lookup returns zero for COUNT, N and NMISS.
- COUNT, N, FREQ, SUM, AVG, STD, VAR, STDERR, CSS, CV and T with
  DISTINCT or UNIQUE share a sort for the same column. Sorting by group
  and argument eliminates duplicate pairs without an unbounded set.
  Missing numbers and blank strings do not count. Numeric dispersion
  uses the same centered moments as CLASS. A mixed summary stores only
  the required count, sum and corrected sum of squares (8, 16 or 24
  bytes per group and distinct argument). A global aggregate on empty
  input yields one row with zero counts and missing measures.
- When SELECT or HAVING needs detail values, the engine saves one summary
  record per group and replays the filtered rows. A stable grouping sort
  lines them up with the summaries. Global summaries skip this sort.
  HAVING runs on each combined row before final ordering or deduplication.
  For all-missing numeric groups, SQL MIN and MAX preserve the lowest and
  highest SAS missing codes. This matters for ties such as `x=max(x)`.
- The plan trace shows `subqueries` and `subquery_write` for all children,
  plus `count_distinct`, `distinct_write`, `remerge` and `remerge_write`
  for the root grouping step. `count_distinct` counts the distinct
  arguments tracked across COUNT, SUM and AVG. Write counts measure
  temporary bytes.

## Complex SQL combinations

For each observation, this example counts how many different amounts
in the same region exceed its amount. For West at 10, only 15 qualifies.

```sas
proc sql;
  create table higher as
  select a.region, a.amount,
         (select count(distinct b.amount)
          from sample b
          where b.region=a.region and b.amount>a.amount) as n_higher
  from sample a
  where a.amount is not missing
  order by 1,2;
quit;
```

`src/sql_plan.zig` binds an outer column to a named slot in the inner
query. Use qualified names when referring to a parent or grandparent.
The engine prepares readers, indexes and expression caches once. Each
invocation borrows the current outer values and sends results directly
to the scalar or membership test. A necessary equality on the first
inner source can restrict the scan to matching keys. The complete filter
still runs. Ranges, OR conditions, joined sources, nested tests and inner
GROUP BY and HAVING can use this path. A correlation in the outer HAVING
reads the current group or remerged row. The trace counts prepared
children in `dependent`, indexed ones in `indexed` and executions in
`calls`. A comparison can use a range index as described below.
Disjunctions without a necessary comparison may still scan the whole
inner input for every outer row.

Simple and searched CASE expressions support numeric and character
results of known type, including conditional aggregates. CALCULATED
can reference earlier projected expressions and filter detail rows.
A forward reference raises an error. In SAS 9.4 M9, a simple rename
such as `x as f` permits `where f=2`. Using `calculated f` requires a
computed expression such as `x+0 as f`. Detail HAVING evaluates after WHERE
using the projected aliases. A compound GROUP BY expression expands
each input alias in parentheses before the scan. Grouping by a function
of a value can combine different values, so projecting that value can
require remerging the counts with the original rows.
`src/sql_set.zig` aligns compatible columns by position or name (CORR).
UNION ALL and OUTER UNION can concatenate directly. UNION, INTERSECT and
EXCEPT use a stable sort and two counts per equal row to implement
duplicate and ALL semantics. INTERSECT binds first. A final ORDER BY
applies to the combined result. The trace counts operators in `sets`.

### Ranges, statement chains and listings

```sas
options memsize=256k;
proc sql;
  create table history as
  select a.region, a.amount,
         (select count(*) from sample b
          where b.region=a.region and b.amount<a.amount) as below
  from sample a;
  select * from history order by region, amount;
quit;
```

The index sorts by an optional equality key followed by a range key.
Two binary searches locate the interval, including ties across disk
pages. A strict bound skips equal values on that side. BETWEEN includes
both endpoints. Additional predicates run on the candidate rows.
A pure range COUNT(*) uses the distance between the endpoints.
For supported single-column summaries the engine keeps a tree of block
totals, counts and extrema. It reads only the partial blocks at the
edges. The tree has a fixed memory allowance, so its blocks grow with
the input. SUM and AVG use this path only when the partial sums are
provably exact. Otherwise they keep the source accumulation order.
The trace counts range indexes in `ranges` and direct summary results
in `shortcuts`. A budget covers operator buffers and the tree. It does
not cap total process memory.

A subquery in ON runs on the candidate pair before outer join padding.
Subqueries in ORDER BY can supply hidden sort keys. Set operations can
combine arms referencing the current outer row with fixed arms. The
engine prepares the readers once and reuses fixed results. A correlated
arm with a large result can still spill on each invocation.

Each query in a simple chain finishes before the next one binds its
inputs. If binding declines, the ordinary interpreter runs only that
statement. Earlier statements are never replayed. A standalone SELECT uses a private WORK buffer.
The first pass measures column widths and the second formats rows.
The trace uses `sink=listing`. The CLI stages large formatted results in
anonymous WORK storage and releases them after the statement succeeds.

### CLI output

The native [output channels](../src/engine/delivery.zig) keep a 16 KiB
window each for the listing (stdout) and log (stderr). A DATA step
releases completed PUT lines in batches and reuses temporary formatting
space after each statement. An unfinished line stays editable for column
pointers and trailing `@`. Eligible SET and INFILE steps can use top-level
FILE PRINT and FILE LOG. PUTLOG stays on the log even during FILE PRINT.

Separate streams drain directly. The CLI checks those writes before
publishing a DATA result. A failed channel reports failure at exit and
never resends a prefix. Large SQL listings have an extra pass over
formatted bytes so a formatting error can discard the statement.
If stdout and stderr share a destination, large pending streams also use
anonymous WORK files. This preserves the listing before the remaining log
and lets %PUT release preceding log entries immediately. Errors that first
occur at final playback cannot undo an already committed table.

The [million-row checks](engine-testing.md#cli-output-checks) measure
child RSS separately from MEMSIZE. A single wide line, accumulated
diagnostics, ordinary procedure reports and external FILE output can
still use extra memory. Embedded and WebAssembly callers keep the
existing in-memory output interface.

Options beyond NOPRINT, statements such as RESET, SELECT INTO, data set
options, mixed character/numeric set columns, formatted grouping keys,
linguistic sorting, unsupported expressions and nesting deeper than 16
child levels can still take the ordinary path. That interpreter can
load whole tables and has its own SQL limitations. Some non-indexable
comparisons can still take quadratic time.

## Grouping contract

- `src/means_plan.zig` accepts one unformatted CLASS key, one numeric VAR,
  NWAY, optional MISSING, and an explicit OUTPUT OUT= with named N, NMISS,
  SUM, MIN, MAX or MEAN statistics. SUMMARY must be silent. MEANS requires
  NOPRINT. The target can be a plain native directory member or a WORK table.
- `src/engine/batch.zig` projects the key and any required measure. Native SAS7BDAT files store
  rows, so page I/O still reads all bytes. Only projected cells are decoded.
  The batch holds up to 1,024 rows, with smaller capacities for small
  budgets. Filtering builds an ordered vector of indexes. On little-endian
  targets, the numeric missing check compares four values at once and
  handles any remainder one value at a time.
- `src/engine/aggregate.zig` keeps one accumulator per distinct measure
  in each group.
  Each input updates frequency, nonmissing count, sum and extrema once.
  NMISS and mean are derived at output. Missing measures count in frequency.
  When every measure is missing the four data-derived results are missing.
  Numeric special missings remain distinct when MISSING is requested.
  Padded character keys use SAS blank comparison.
- Small group sets use one pass. Output references are sorted by key before
  emission. When the hash table or final ordering vector exceeds its share,
  all hash state is released before replaying the same input through
  `external_sort.zig`. The sort receives only keys and measures.
  Its final merge feeds a single-group accumulator directly. Equal keys
  preserve input order for reproducible floating-point sums. No partial
  hash results are emitted and no sorted copy of the entire file is saved.
- `src/engine/budget.zig` caps live allocation requests for the native reader
  and writer, batch columns, selection indexes, hash state, run buffers,
  block pool and sort indexes together. A child budget limits hash growth
  to half the remaining space. The sort leaves a quarter of the available
  space for indexes and other allocations. Exhaustion reports an error and
  discards the temporary result. This limit excludes pre-existing WORK
  tables, interpreter and descriptor state, label sidecars, allocator
  overhead and the rest of the process. Very wide rows and columnar spill
  indexes can exhaust a small budget even with spill available.
- The native file is published last, after [staging its companions](#storage-failure-handling).
  An unsupported shape, formatted CLASS,
  unsupported ODS or observation settings and other ineligible inputs use the
  ordinary interpreter, which can materialize data. An execution error
  after selecting a plan does not trigger an unbounded retry.

## Inspect and test

Use [the engine checks](engine-testing.md) for each engine change.
`zig build engine-check` runs the existing gate before comparing seeded
queries and measuring fixed workloads. The individual probes below help
isolate a failure.

With MEMSIZE set, `OPENSAS_PLAN=1` traces eligible plans to stderr.
For DATA, `selected` counts observations passing WHERE and the input range.
The `output` field counts
writes, including repeated OUTPUT statements. For SORT, `scan=memory`
identifies a materialized table. Its output count precedes the procedure's
separate duplicate handling. Native SORT reports the final output count.

For grouped SQL, MEANS or SUMMARY the trace includes the grouping strategy.
It reports source, projection size, filter, batch count,
rows, groups, peak accounted bytes, sort runs and logical spill I/O. A
declined plan reports `fallback=ordinary` or `declined=strict` with a reason.
The `replayed` field records
how many input rows the first scan read before switching strategies.
The final row and batch counters describe the successful pass.

```sh
OPENSAS_PLAN=1 zig-out/bin/opensas example.sas
python3 -B scripts/check_group_query.py
python3 -B scripts/check_group_query.py --scale-only --rows 100000 --kib 256
python3 -B scripts/check_group_query.py --scale-only --rows 100000 --kib 4096
python3 -B scripts/bench_query.py --rows 250000 --kib 256
python3 -B scripts/bench_query.py --chain --rows 100000 --kib 256
python3 -B scripts/bench_query.py --chain --rows 100000 --kib 256 --expect-spill
python3 -B scripts/bench_query.py --join --rows 100000 --kib 256 --expect-spill
python3 -B scripts/bench_query.py --join --rows 100000 --kib 256
python3 -B scripts/bench_ordered.py --rows 100000 --mib 2
python3 -B scripts/bench_ordered.py --rows 100000 --mib 2 --work
python3 -B scripts/bench_group.py --proc sql --rows 100000 --groups 5003 --kib 256 --expect sorted
python3 -B scripts/bench_engine.py --pipeline --rows 100000 --mib 2
python3 -B scripts/bench_group.py --rows 100000 --kib 2048 --expect hash
python3 -B scripts/bench_group.py --proc means --rows 100000 --kib 256 --expect sorted
```

The grouped query check runs small synthetic SQL examples through the
ordinary interpreter and two memory budgets. It compares ordered rows,
SQLOBS and SQLRC and requires actual disk spill in the suite. It also
compares HAVING with a separate filter on the grouped table and checks
that a failed spill publishes no result or temporary files. The scale
check independently computes the expected groups in Python and checks the
native output file. This avoids materializing the large input in the
ordinary interpreter. SAS 9.4 is the reference for language behaviour.

The grouping benchmark creates a four-column file, times one CLI process
and checks the persisted groups independently in Python. It checks exact
counts, sums, extrema, key order and _TYPE_. Mean tolerance is 1e-12 relative
or absolute. Generated files are temporary. Peak RSS and accounted bytes
measure different things. Spill counters record logical file traffic.

The pipeline benchmark verifies both the full stable permutation and the
final group counts and sums. It rejects a missing plan or a peak above
the configured budget. The budget covers engine allocations per step.
Session tables, row views, diagnostic logs and interpreter state are
additional. In a browser without file I/O the buffer pool emulates disk
storage in memory. Its backing allocations can exceed the resident limit.
