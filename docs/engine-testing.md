# Engine checks

Run `zig build engine-check` from the checkout root for every engine change on macOS or Linux. It runs the existing gate, then tests the same CLI against a reference database and times fixed workloads. It needs Zig 0.16.0 and Python 3.10+ with the standard SQLite module. The portable `zig build gate` remains independent of Python. The supplemental corpus still has its own command.

For each new operator or optimization, include a small exact result, an example in the generator where appropriate, and a fixed performance case if the change can affect resource use. Reduce a failure to an ordinary Zig or corpus regression before fixing the engine. Keep data synthetic. Check SAS-specific semantics against SAS 9.4 and record the release.

## Reproduction

```sh
zig build engine-check
zig build engine-check -- --seed 94 --cases 64
zig build install
python3 -B scripts/check_engine.py --seed 94 --only 3
python3 -B scripts/check_engine.py --verify-only --cases 200
python3 -B scripts/check_engine.py --perf-only
python3 -B scripts/test_engine_check.py
```

A local run prints a fresh seed. CI uses its run number for a reproducible changing seed. An index has its own random stream, so replaying a late failure does not require running its predecessors. A failure prints the SQL, seed and case. Use `--only` with the same seed and generator revision. The script creates input tables once per phase in a temporary directory under `.zig-cache`. It checks for 128 MiB free and deletes temporary input and output after use. Increasing `--cases` increases work, not the size of an individual dataset.

## Session settings

Run `python3 -B scripts/check_settings.py` after installation. The
[check](../scripts/check_settings.py) also runs in the engine suite.
The [portable example](../tests/fixtures/stream_settings.sas) numbers
nine rows and assigns odd IDs to group 1. SAS OnDemand
`9.04.01M9P06052025` supplied these results with FIRSTOBS=2 OBS=4.

| Operation | Observed result |
| --- | --- |
| SET or SQL with WHERE g=1 | IDs 3, 5, 7 |
| SET with IF g=1 | ID 3 |
| Local FIRSTOBS=1 OBS=3 and WHERE g=1 | IDs 1, 3, 5 |
| SQL WHERE g=1 with only OBS=3 or only FIRSTOBS=3 | IDs 3, 5 or 5, 7 respectively |
| Descending SORT, then a separate SORT with WHERE g=1 | IDs 4, 3, 2 and 7, 5, 3 respectively |
| SUMMARY and SQL GROUP BY g | Group 0 sums to 6 and group 1 to 3 |
| INFILE with only FIRSTOBS=1 or only OBS=3 | Records 1 through 4 or 2 through 3 respectively |

The SET read with WHERE returned NOBS=9 throughout. END= was true only
on ID 7. After resetting FIRSTOBS, OBS=0 created empty DATA, SORT and
SQL tables. A self-join on ID with an outer odd-group filter returned
just ID 3. That join and the SORT with WHERE use ordinary execution.
The [execution rules](shared-execution.md#observation-limits-and-ods)
list the strict boundaries.

ODS EXCLUDE ALL suppressed the listing while OneWayFreqs captured
frequencies 4 and 5. SAS also captured id_Sum=45 from MEANS. The
[Summary checks](#summary-capture) exercise that capture mechanism.
The settings tests use the FREQ object and separately compare one-use
and persistent selection across SORT, SUMMARY, SQL CREATE and SELECT.

The generated checks compare SET and ordered SQL against 24 independent
Python slices per seed. A 1,100-row input crosses batch boundaries at
128 and 512 KiB. Its 17,600 bytes of WORK rows spill at the lower budget.
The DATA step stops at ID 1,029 after the 515th odd match. OBS=0 reads
zero batches. When the SQL grouping hash table fills, a sorted replay
retains all 484 groups and the sum of 249,744. Twelve strict refusals require a named reason, status 1,
unchanged permanent files and no temporary traffic. An additional pipe
check preserves the sentinel bytes and the original WORK target. Every
session must finish with zero live WORK bytes.

## DATA array checks

Run `python3 -B scripts/check_arrays.py` after installing the CLI.
The [engine suite](../scripts/check_engine.py) runs these checks and
times a three-column running sum. The D05 build declined the first
array step under strict execution.

SAS OnDemand `9.04.01M9P06052025` supplied 48 marked lines and three
partial initialization warnings for the
[fixture](../tests/fixtures/stream_arrays.sas). All matched ordinary
execution, strict WORK and strict permanent tables. Each bounded run
used 14 ordered DATA plans at 256 KiB, including a scan of inline
records. The two output tables had 4 rows by 11 columns and 8 rows
by 3 columns.

| Case | SAS and OpenSAS result |
| --- | --- |
| Partially initialized numeric array | After writing 8 and 9 into the remaining slots, all four observations reported 7, 8 and 9. |
| Character and numeric special lists | Each list counted two variables. Temporary slots were invisible. The second character value was `yy` with declared length 4. |
| Zero-based and multidimensional indices | The two-by-two grid ended with 6, 12, 4 and 8. Each axis was checked independently. |
| Subscripted INPUT | Reading a position and value on the same record left the two cells at 9 and 7. |
| Bad write and bad PUT | Separate negative probes stopped at index 3 after two successful iterations. The unfinished PUT ended with `vx=10 vy=20 i=3 _ERROR_=1 _N_=1`. |

OpenSAS reports the bad index and local line number with column 0.
SAS Studio reports the line and column in the submitted code.
The error checks compare the stopping point, values, flags and status
without requiring identical diagnostic wording or source coordinates.

The [generator](../scripts/check_arrays.py) varies signed lower bounds,
width, missing values and input values, then walks each array backwards.
Python predicted 1,988 rows per execution path for seeds 3321 through
3352. The fixed cases also cover DO OVER, lists, WHILE, UNTIL, LEAVE,
CONTINUE, generated rows, direct POINT= reads, external INPUT and
2,049 character updates in one iteration. Ordered tests check resets
at FIRST.id during MERGE, assignment during UPDATE and a single LAG
queue shared by two array elements at the same call site.

| MEMSIZE | Rows | Peak tracked operator bytes | Temporary bytes written and read back |
| --- | ---: | ---: | ---: |
| 128 KiB | 65 | 113,214 | 0 |
| 128 KiB | 513 | 113,214 | 18,468 |
| 128 KiB | 2,049 | 113,234 | 73,764 |
| 1 MiB | 2,049 | 264,790 | 0 |

Every output row matched, including the previous character value for
each of three rotating cells. WORK held zero live bytes at exit. A
second pass read the input from disk WORK and reproduced the total
4,200,450. The measurements cover allocations tracked by the operator.
They exclude the CLI, source text and session metadata.

An invalid second subscript on row 1,001 stopped a mixed permanent and
WORK write after spilling. The old data, labels and CSV stayed
byte-identical. The [pipe checks](../scripts/check_resources.py)
leave the source unread and the original destination intact when an
array exceeds MEMSIZE or a subscript uses an unsupported function.
The [cancellation test](../src/storage_fault_test.zig) interrupts a
loop after staging rows and checks the prior table. The one-byte
MEMSIZE test distinguishes failure at buffer reservation for a
generated loop from failure at the first WORK write for a loop
using CALL MISSING on the ordinary path.

The timing case reads 2,049 observations from a permanent table. D05
fell back to ordinary execution. D06 used eight batches, peaked at
77,494 tracked bytes and wrote no temporary data. Both returned the
same sum, 4,200,450. In 15 alternating Debug pairs after warmup,
the medians including process startup were 46.54 ms for D06 and
47.96 ms for D05. The check guards against regressions. This small
sample does not establish a general speedup.

## Held INPUT and record pointer checks

Run `python3 -B scripts/check_records.py` after installing the CLI.
The [engine suite](../scripts/check_engine.py) runs these checks and
times a held `@@` scan. The D06 build declined `@`, `@@`, `/` and `#n`.

SAS OnDemand `9.04.01M9P06052025` supplied 76 marked lines for the
[fixture](../tests/fixtures/stream_records.sas). All matched ordinary
execution and a strict 256 KiB run. Keep the explicit iteration caps.
TRUNCOVER with `@@` can stay on an exhausted record in SAS. OpenSAS
raises an error if an exhausted record stays held without a reachable
iteration limit. MISSOVER with `@@` raises the SAS inconsistency
error. Never rerun an uncapped held-record job in SAS.

| Case | SAS and OpenSAS result |
| --- | --- |
| Trailing `@` then a second INPUT | The second read resumes at the held column. |
| Default FLOWOVER with `@@` | Values continue across lines. END= is 1 on the last complete groups. |
| `/` and `#n` | The next group starts after the furthest record read. Going back does not slide that origin. |
| External `#2` then `#1`, and `/` | M9 set END=1 on the last complete group. LENGTH= and `_INFILE_` still described the earlier selected line. |
| DSD quoted comma | The comma stayed inside the field across `@@`, `/` and a second INPUT after `@`. |

A live M9 rerun confirmed the 76 lines and all three expected errors.
On a separate two-line input (`1 2` and `3 4`), SAS returned the first
pair followed by three missing pairs for each of `_N_=5`, `4<_N_`,
`_N_>4` and `_N_>=5` with STOP before the read. The checker also
tests STOP after INPUT and both operand orders. Local safety tests
use an independent tripwire for DELETE, RETURN, a subsetting IF,
a missed equality and a noninteger equality. Skipping a STOP must
not keep an exhausted record alive.

The generated oracle uses default `@@` pairs and complete `/` groups.
The same rows run in ordinary mode and strict 256 KiB and 1 MiB modes.
Seed 94 matched 185 rows per configuration (555 total). Seed 3322
matched 162 per configuration (486 total). Offsets
16,383, 16,384 and 16,385 split whitespace, commas, quotes, LF and
CRLF. A depth-3 `#` history with default LRECL succeeded at 128 KiB.
`#0` and an overflowing `#n` fail before reading. A 32 KiB budget
rejects a depth-3 history with LRECL=500000 and leaves a FIFO unread.
A late STOPOVER error preserves the previous permanent table. SIGINT
during a three-record advance reports one cancellation error and
leaves the original destination intact.

Independent INPUT statements still decline in strict mode. Variable
`#` pointers and `INFILE N=` remain unsupported.

## Multiple DATA output checks

Run `python3 -B scripts/check_outputs.py` after installing the CLI.
The [engine suite](../scripts/check_engine.py) includes the same
correctness tests and a separate paired timing check. The D04 build
declined the first multi-output step in strict mode.

SAS OnDemand `9.04.01M9P06052025` supplied 69 marked lines for the
[example program](../tests/fixtures/stream_outputs.sas). They matched
ordinary execution, strict WORK and strict permanent tables after
normalizing the libref in SYSLAST. Each strict run at 256 KiB required
11 multi-output plans and 25 destination records.

| SAS case | Observed result |
| --- | --- |
| A, B, C, E | A retained both 10 and 11 after DELETE. B retained 10. C received the changed tag. E had zero rows and set SYSLAST and SYSNOBS. |
| F through K | Bare OUTPUT wrote both tables. Implicit output respected the subsetting IF. Repeating K wrote two copies. |
| M, N, P, Q, X, Y | The output filter used the renamed cost. Two KEEP= lists using the old ID after RENAME each produced a warning. The new name selected the expected fields. |
| U, V, CARDS, S1, S2, L1, L2 | STOP retained prior writes. Inline records, SELECT with RETURN and a generated loop routed observations in order. |
| Undeclared destination | SAS reported error 455-185 even inside IF 0. Both OpenSAS paths rejected the step before the first PUT. |

The [Python checks](../scripts/check_outputs.py) independently compute
the expected sequence for each destination. Seeds 3320 through 3351
matched 5,357 generated rows per execution path. Additional local checks
cover external INPUT, reverse POINT=, two transactions on one MERGE
key and automatic output to both tables after UPDATE.

A 2,049-row input feeds mixed WORK and native destinations, followed
by a split that replaces one input. Both budgets returned the same
5,123 rows. At 128 KiB the larger WORK tables spilled and a one-row
table stayed resident. At 1 MiB all the WORK tables stayed resident.

| MEMSIZE | Peak tracked operator bytes | Temporary bytes written | Temporary bytes read |
| --- | ---: | ---: | ---: |
| 128 KiB | 86,140 | 57,372 | 57,372 |
| 1 MiB | 398,260 | 0 | 0 |

Three destinations held steady at 61,622 tracked bytes for 65, 513
and 2,049 input rows. Four tables of 1,024 one-byte rows each fit in
packed buffers. Their expanded cells exceeded the combined allowance
at 128 KiB, so all four went to disk. The 1 MiB run kept all four in
memory. These measurements cover operator allocations. Session state
and the source program have separate lifetimes.

[Resource checks](../scripts/check_resources.py) leave a one-shot pipe
unread on a locked secondary output, a bad predicate, duplicate target
or unknown OUTPUT name. The recovery check damages the last native
page and requires evidence that 1,000 rows were staged before failure.
Both prior members and their label and CSV files must remain byte-identical.
[Fault tests](../src/storage_fault_test.zig) interrupt the second writer,
cancel between publications and fail installation of the second label
or native file. See the [limits on recovery](shared-execution.md#multiple-data-outputs).

The paired Debug check splits 2,049 observations between two WORK tables,
then reads them back and checks the count and ID sum of 2,100,225.
Fifteen alternating pairs after warmup took a median 29.11 ms on D05
and 29.10 ms on D04, including process startup. D04 used its ordinary
fallback. D05 required a bounded multiple-output plan at 128 KiB.

## Direct SET checks

Run `python3 -B scripts/check_direct.py` from the project root after
installing the CLI. The [engine suite](../scripts/check_engine.py) runs
the same checks with its own seed. The [fixture](../tests/fixtures/stream_direct.sas)
combines tiny SAS OnDemand programs with four lookup rows and eight
driver rows. SAS `9.04.01M9P06052025` produced 111 marked log lines.
All matched in ordinary execution, strict WORK and strict native runs.
Each strict run at 256 KiB required nine keyed and six positional plans.
A separate request for an undeclared index failed in SAS and both
OpenSAS modes.

| Case | Observed SAS behavior |
| --- | --- |
| K0–K3, L | Key 2 returned 20 and 21 in input order, then 1230015 in `_IORC_`. The payload stayed at 21. Changing keys, / UNIQUE and KEYRESET= restarted the search. |
| P, T, B | Zero, a missing position and a position past EOF set `_ERROR_`. IN= kept the last contributing member. |
| R, W, F | Reverse reads crossed a member boundary. FIRSTOBS=2 and OBS=2 left all four physical rows addressable. Position 4.9 read row 4. |
| E, I, C | A successful read preserved a previous error. A failed key cleared IN=. KEYRESET= returned to zero on hits and misses. Driver and lookup reported eight and four rows respectively. |
| SAVED, Z, A | Temporary control variables stayed out of the output. KEY= with an explicit stop on exhaustion wrote the two matching rows automatically. |

The [Python check](../scripts/check_direct.py) also verifies first-read
misses on empty and nonempty tables, conditional reads, durable index
definitions and removal of a stale definition on replacement. Eight
generated cases beginning at seed 3319 matched 1,974 rows per execution
path. Another 24 cases at seeds 3327 through 3350 matched 5,760 more
rows per path. Expected keys and positions come from Python lists.

A 2,049-row native table forces multiple pages. One key has 1,025
matches followed by two misses. The 128 KiB run spilled the WORK input,
the result and 43,029 bytes of ordered index records. It peaked at
82,069 tracked operator bytes. At 1 MiB the same rows stayed in memory
with a peak of 327,372 bytes and no temporary I/O. In both runs a
sequential cursor and a reverse cursor read the same member independently.
At 65, 513 and 2,049 reverse probes, the discard step stayed at 448
tracked bytes on disk WORK and 53,504 on native input. These are operator
measurements on small files. Process memory and the OS page cache are
separate.

A damaged last page caused an error after 1,000 rows had reached staging.
The original table, CSV and index metadata survived. The storage fault
tests also interrupt positional and keyed probes. The paired timing check
compares 2,049 reverse reads with the previous executable, requires a
bounded candidate plan and checks the position-weighted sum 2,869,607,425
on every run. The Debug medians over 15 pairs including process startup
were 22.28 ms with bounded reads and 22.82 ms on D03 with ordinary
execution. D03 lacks KEY=, so the timing check only compares POINT=.
See [direct SET access](shared-execution.md#direct-set-access)
for the supported syntax and limits.

## Ordered UPDATE checks

Run `python3 -B scripts/check_update.py` with an installed CLI. The
[engine suite](../scripts/check_engine.py) also runs the [UPDATE
checks](../scripts/check_update.py) with its own seed. The [SAS
fixture](../tests/fixtures/stream_update.sas) collects the successful
OnDemand probes into one program. Its ten tiny input members contain
46 invented observations in total.

SAS OnDemand `9.04.01M9P06052025` supplied 117 marked PUT lines plus
four duplicate-master warnings. Each of the ordinary, strict WORK and
strict native runs matched all lines after spacing normalization. The
strict runs at 256 KiB each reported 13 UPDATE plans. The D02 interpreter
printed only 100 marked lines and got several values wrong.

| Case | SAS result |
| --- | --- |
| M, R | Six masters and nine transactions yield eleven DATA step iterations and nine stored rows. The second change on key (1, B) keeps X=91 and changes Y from 5 to 6. |
| N, W, S | NOMISSINGCHECK overwrites ordinary missing values. Filtering precedes each member's observation window. One shared IN= flag is set by either input. |
| E, A | Two empty inputs run the pre-read prefix once. A zero-observation transaction input leaves each master intact. |
| D, O, F | Only the first duplicate master gets both changes. A program assignment makes 7 become 107 and then 207. Later masters set _ERROR_=1 and each gets a warning. |
| X | Explicit OUTPUT writes nine intermediate observations from an empty master and nine transactions. |
| T, P, K, Z | Default UPDATE turns numeric ._ into plain missing. A final DELETE drops that observation, including its earlier intermediate changes. The prefix runs again on the final read attempt. |
| C, U | A lone underscore clears a character value by default. Double underscores, an underscore followed by letters and a leading space are distinct. NOMISSINGCHECK preserves the underscore. |

An independent Python model groups the changes by key, applies them in
input order to the first master and inserts new keys. Seeds 1–30, 94
and 3318 matched 1,908 output rows per execution path across the two
missing-value modes. Every comparison includes the source mask and the
iteration that wrote the row.

The boundary case uses the same 1,026 native master rows and 2,051
transactions at both limits. One key takes 2,049 changes. X becomes 91
on the first change, then the program increments it once per iteration
to 2,140. A new character value on transaction 1,025 survives later
refills. All 1,027 output rows match after reading WORK back.

| MEMSIZE | Transaction and output storage | Input batches | Tracked peak bytes | Temporary bytes each way |
| --- | --- | ---: | ---: | ---: |
| 128 KiB | Disk | 18 | 53,504 | 147,768 |
| 1 MiB | Memory | 5 | 222,294 | 0 |

With a single master and discarded output, 65, 513, 1,025 and 2,049
transactions each used 65,234 tracked bytes with zero temporary reads
or writes. The tracker covers the engine operator, excluding whole
process memory and diagnostic output.

SAS also rejected the P case without the preceding `length v $8;`.
A bare, unformatted `put v;` before the read gives an otherwise
undeclared V the numeric type. Both incoming character definitions
then conflict. The old interpreter ran the step. The ordinary and
strict runs now report the two type errors before printing any rows.
A regression test also checks that an existing target survives.

A separate SAS failure probe used master keys 1, 3 and transaction
keys 1, 4, 2. SAS printed keys 1 and 3 before the ordering error. The
strict run checked that prefix and preserved an existing destination.
The checks also cover a late backward key on either input, a missing BY
statement or key, NOTSORTED, an extra input, a 48 KiB budget failure
and a damaged last page after explicit OUTPUT. A successful same-file
replacement reads two windows from one file and checks the published
result in a new process. The [cancellation test](../src/storage_fault_test.zig)
interrupts a single transaction group after 1,100 iterations of explicit
output. It verifies that the old dataset, CSV, labels and an open reader
are intact and that no staging files remain.

The full paired performance check with `--reference` also times an
UPDATE at 128 KiB. Each master has a single change so the old and new
builds execute equal numbers of iterations. One additional key is
inserted. Both builds must return 1,027 iterations and a total of
528,905. The check verifies the bounded plan, alternates run order
after warmup and repeats a suspected regression on fresh samples.
The paired run took a median 23.70 ms with bounded UPDATE and 25.57 ms
with the previous ordinary fallback. A separate 15-pair run after the
suite took 23.01 and 24.05 ms respectively. These Debug measurements
include CLI startup and cover only the small fixed example.

## Ordered match-merge checks

Run `python3 -B scripts/check_merge.py` after installation. The
[engine suite](../scripts/check_engine.py) also runs the [check](../scripts/check_merge.py).
The [WORK fixture](../tests/fixtures/stream_merge.sas) uses eight rows
on each side and an empty third member. SAS OnDemand
`9.04.01M9P06052025` supplied 58 marked PUT lines in two submissions.
After normalizing spacing, the ordinary interpreter and strict WORK
and native runs at 256 KiB matched all 58. The earlier interpreter
differed on nine rows involving held assignments and IN= flags.

| SAS case | Expected behavior |
| --- | --- |
| M | For key (1, B), the pairs are (11, 101), (12, 102), (12, 103). Ordinary and special missing keys stay distinct. The descending second key changes within group 1. |
| H | When a source stops advancing, its column keeps the assigned 99 or 88 until the group changes. A later source can overwrite a shared character column with a blank. |
| W | Independent limits after WHERE produce six rows. |
| S, F | Both inputs may use the same IN= variable. An explicitly cleared flag stays zero until the source advances again. |
| E, R | Two empty inputs run the prefix once. Repeated references with independent ranges produce eight rows. |

SAS issued the repeated-key note at step end in M, H, S and F.
Three existing log fixtures now include this note. A separate Python
model aligns three ordered sources, filters rows and checks every value,
shared-column overwrite, source mask, group flag and final row. Seeds
1–30, 94, 3316 and 3317 matched 2,132 generated output rows in both modes.

The boundary check merges 1,026 left rows with 2,051 right rows.
At 128 KiB the left member spills to disk WORK. A group of 2,049 rows
holds a character value for 1,024 iterations after the last left match.
All 2,052 output rows match again at 512 KiB.

| MEMSIZE | Input batches | Tracked peak bytes | Temporary bytes each way |
| --- | ---: | ---: | ---: |
| 128 KiB | 10 | 53,504 | 196,992 |
| 512 KiB | 5 | 131,240 | 164,160 |

Using the same native files with a two-row left group, the right group
grows from 65 to 513, 1,025 and 2,049 rows. At 128 KiB the discard sink
uses 65,106 tracked bytes at every size with zero temporary reads or writes.
This isolates group length from output size.

For the local timing check, merge both complete native files at 128 KiB.
Accumulate X + Y in a retained sum for key B and print the sum and _N_
only at END=. Both builds produced 2,052 iterations and 3,675,650.
During compilation, seven alternating Debug runs after warmup took a
median 46.20 ms with ordinary fallback and 49.19 ms with bounded MERGE.
Once the build and regression suite had finished, 15 alternating pairs
took 31.17 ms and 30.84 ms respectively, including startup. The small
slowdown did not repeat. These measurements cover one short job.

A repeated native input can also be the destination. A separate process
checks the replacement. A backward key after 1,100 observations, a missing
BY column, NOTSORTED and a 48 KiB budget failure all preserve the previous
native file. Strict mode declines a mixed MERGE and SET step before reading rows.

## Positional MERGE checks

The [same check](../scripts/check_merge.py) runs a
[six-row example](../tests/fixtures/stream_merge_position.sas) without BY.
SAS OnDemand `9.04.01M9P06052025` produced 14 marked lines. The ordinary
interpreter, strict WORK and strict native runs matched every line after
spacing normalization. Each strict run required five MERGE plans. The
previous build declined even a plain two-input positional MERGE.

| SAS case | Expected behavior |
| --- | --- |
| M, R | Four rows paired with two produce four iterations in input order. A later blank overwrites a shared tag. After the second row the short member's Y is missing even after assignment, its IN= flag is zero and the long member supplies the tag. Reversing input order changes which tag wins. |
| W | Filtering each input before FIRSTOBS= pairs X=21 with Y=8. The last row has X=41 and missing Y. |
| S | Two windows on the same source with one shared IN= flag yield 11, 21 and 41. |
| P | Two empty inputs execute the prefix once and never reach the statement after MERGE. |

Across the same 33 seeds, an independent Python model paired filtered
observations from three inputs by position. All 1,390 result rows matched
in both modes, including shared columns, source flags and END=.

At 128 KiB the 1,026-row disk WORK member and 2,051-row native member
produced 2,051 observations across 10 input batches. Reading the result
back from disk WORK confirmed every row. Peak operator memory was 53,504
bytes with 164,096 temporary bytes each way. At 512 KiB the left input
stayed in memory, and five batches produced the same result at 130,654
tracked bytes with 131,264 temporary bytes each way.

With a two-row left input and discarded output, growing the right side
from 66 through 514 and 1,026 to 2,050 rows held the tracked peak at
65,106 bytes with zero temporary I/O. These figures exclude process and diagnostic memory.

A 48 KiB budget failure preserved the previous native file. Hiding the
last page's observations in the right member allowed 1,100 iterations
to run before the reader reported damage. That failure also preserved
the previous destination.

For the timing check, read both native members at 128 KiB and retain
the sum of X and Y for the first 1,026 rows. Print only at END=. Both
builds produced 2,051 iterations and a sum of 1,052,676. After warmup,
15 alternating Debug runs per build took a median 28.88 ms with ordinary
fallback and 27.47 ms with strict positional MERGE, including startup.
These timings cover one small job.

## Concatenated SET checks

Run `python3 -B scripts/check_concat.py` after installation. The
[engine suite](../scripts/check_engine.py) also runs these checks with its
own seed. [The SAS fixture](../tests/fixtures/stream_concat.sas) uses only
WORK. SAS OnDemand `9.04.01M9P06052025` supplied 34 log lines, normalized
for spacing, for the [comparison](../scripts/check_concat.py). The
ordinary interpreter and strict WORK and native runs at 256 KiB matched.

| Case | Result observed in SAS |
| --- | --- |
| A, B, C | The first descriptor sets the width. BCDEFG becomes BCD with width 3 and BC when an empty width-2 table comes first. An earlier LENGTH of 7 keeps BCDEFG. |
| P | With two empty tables, the prefix prints NOBS=0 once. Nothing follows SET. |
| Q, R | The prefix sees the previous row, including one final iteration. Assigned values of columns absent from a member persist within it and clear at the next member. |
| S | Member limits select IDs 1 and 4. NOBS=4 and only ID 4 has END=1. |
| T | A shared IN= variable is 1 on all four rows. The old interpreter cleared it for the first two. |

The local boundary check reads 1,025 rows of disk WORK, 1,023 native
rows and the first 1,024 rows of that WORK table again. It checks all
3,072 rows, including LAG, RETAIN and NOBS=3,073. At 192 KiB the observed
operator peak was 55,330 bytes across the job. WORK wrote 214,039 bytes
and released all storage. A 96 KiB check reads nine distinct native files
and repeats the destination as an input before replacing it. A fresh
process reads the ten rows back. Generated cases vary source order,
repetitions and independent observation windows after WHERE. Seeds
1–20, 94 and 3315 passed 176 such cases.

For a small timing comparison, use the two native inputs from
`boundary` and read `o.one o.two o.one` at 192 KiB. Add ID to a retained
sum and print it only at END=. Both builds read 3,073 rows and returned
1,575,426. Seven alternating Debug runs after warmup, including startup,
took median 38.07 ms with ordinary fallback and 35.67 ms with strict
concatenation. The strict operator peaked at 56,858 tracked bytes and
wrote no temporary data. These timings describe one local example.

A type conflict, a missing WHERE column and damage discovered after two
rows each leave the existing native output byte-for-byte intact. Strict
mode declines multi-input SET with BY before reading rows.

## Parallel SORT checks

After installation, run `python3 -B scripts/check_parallel_sort.py` or the
full engine suite. The [SAS program](../tests/fixtures/stream_parallel_sort.sas)
uses only WORK. Its 17 rows exercise ._, ordinary and special missing values,
a descending character key and ties. EQUALS keeps input order. NODUPKEY
keeps IDs 4, 16, 2, 6, 13, 1, 3 and 9. The second case uses 2,049 rows
and checks all 14 survivors. The strict CLI run must actually start a
helper for the second case. SAS OnDemand `9.04.01M9P06052025` matched all
56 IDs in order across both 17-row sorts and both sets of survivors.
SAS reported 9 and 2,035 rows removed respectively. The thread count
and resource checks come from the local CLI.

The [generated test](../scripts/check_parallel_sort.py) compares all 16,387
ordinals and 22 survivors with Python's stable sort. It uses an 18-byte
row, about 288 KiB of packed data. Repeated runs vary the budget, the
THREADS option and deduplication. At 896 KiB the test requires both initial
runs to use a helper, and the spill byte count to match serial execution.

| MEMSIZE | Active sorting threads | Merge passes | Bytes written to sort runs |
| --- | ---: | ---: | ---: |
| 128 KiB | 1 | 2 | 589,932 |
| 896 KiB | 2 | 1 | 294,966 |
| 2 MiB | 2 | 0 | 0 |

The [Zig regression](../src/engine/external_sort.zig) forces eight uneven
runs through three two-way merge passes. It checks every ordinal, repeats
with deduplication, and cancels after spill during worker dispatch and
during a merge. The [replacement test](../src/storage_fault_test.zig)
cancels with a slice borrowed by a helper. It checks the old table,
sidecars, a held reader, live WORK space and subsequent recovery.
The [budget test](../src/engine/budget.zig) checks that an optional
reservation respects the parent limit and leaves space for the writer.

## Summary capture

Run `python3 -B scripts/check_ods.py` after installation. The
[engine suite](../scripts/check_engine.py) also runs these checks with its
own seed. The [five-row program](../tests/fixtures/stream_ods.sas)
replays the key SAS OnDemand `9.04.01M9P06052025` cases in temporary WORK.

| Request under ODS EXCLUDE ALL | SAS result |
| --- | --- |
| MEANS, VAR Amt | Amt_N=3, Amt_Mean=3, Amt_StdDev=2, Amt_Min=1, Amt_Max=5 |
| MEANS, CLASS grp, VAR Amt y | A, B and C with NObs 2, 2 and 1. A has sums 4 and 10. C has two missing sums, two zero counts and one missing observation per variable. |
| SUMMARY PRINT, BY b | The two rows have Amt_N of 2 and 1 and Amt_Sum of 4 and 5. |
| MEANS NOPRINT, silent SUMMARY or WHERE 1=0 | No table. The log warned that the requested object was absent. |

TRACE showed `Means.Summary`, `Summary.ByGroup1.Summary` and
`Summary.ByGroup2.Summary` using template `base.summary`. The
[checks](../scripts/check_ods.py) also cover named selection, NONOBS,
numeric precision under MAXDEC, missing CLASS keys and the ten rows
from WAYS 0 1 2. Zig tests check the M9 column attributes and the 30-byte
generated statistic names observed for a 32-byte variable. A fresh process
reopens a native result and checks 13 names, formats, labels and lengths.
The nine-row C11 case now saves id_Sum=45 and the next procedure
leaves that output alone.

Each seed compares 18 generated requests across 18 statistics with
ordinary execution. A 2,200-row input forces sorted replay at 128 KiB.
The following DATA step reads all 1,100 rows of the 24-column WORK
result and checks the group order, totals and dispersion. Empty and
silent requests and five strict refusals must preserve earlier native
files byte for byte. See [the execution limits](shared-execution.md#saving-a-summary-table).

### Visible Summary reports and weighted percentiles

Run `python3 -B scripts/check_ods_report.py` or the engine suite.
The [15-row program](../tests/fixtures/stream_ods_report.sas) ran on SAS
OnDemand `9.04.01M9P06052025`. The [test](../scripts/check_ods_report.py)
compares all 15 saved rows across WEIGHT, EXCLNPWGT and FREQ with WEIGHT
at 128 and 256 KiB. Listing text is compared separately with ordinary
OpenSAS execution. The SAS log supplied the numeric references.

- A missing weight removes the measurement from both N and NMISS.
  By default nonpositive weights count toward N and extrema. EXCLNPWGT
  retains the CLASS level and NObs even when no eligible values remain.
- Values 2, 5 and 9 with weights 0.1, 0.2 and 0.3 give median 7.
  The zero-weight group has SUM=0 and missing percentiles.
- At 128 KiB, 2,200 generated observations force disk replay for 1,100
  visible groups with two analysis variables. Checks compare every line
  across narrow panels, reopen the native table and exercise all 15 fixed
  percentiles on a single group. A selected BY page still saves all groups.
  An out-of-order input must leave the prior file intact and print no rows.
- Each seed compares 24 generated reports with ordinary execution. Two
  observations with FREQ=1,000,000 each yield N=2,000,000 and median 3
  without expanding the input or writing any temporary data.

## DATA step checks

The engine check also runs a WHERE filter, LAG, a conditional LAG2 and
DIF over 1,023, 1,024 and 1,025 input rows. At 256 KiB and 8 MiB it
requires the ordered plan, checks batch counts and compares every
result against independent queues. The corpus includes two identical
LAG calls at separate sites, a short character assignment and two
cursors reading the same disk-backed WORK member through EOF and rewind. A 5,000-row
job breaks BY order after staging rows on disk. It must issue its
first PUT exactly once and leave the prior member unchanged.

[External INPUT checks](../scripts/check_infile.py) compare CSV rows with
Python's CSV reader and compare the SAS log with the ordinary interpreter.
The seed drives 36 combinations of record windows, delimiters, short lines,
column ranges and informats. Fixed tests cover a split CRLF, a 300,000-byte
record, character queues, an empty file, a failed WORK replacement and
both memory and disk destinations. The [SAS 9.4 M9 reference](../tests/fixtures/stream_pad.sas)
checks PAD and NOPAD with fixed fields and a blank record. PAD reports
LRECL for every LENGTH= value. Reading BZ4. after two character columns
gives 1200, 0, 0 and 123. NOPAD reports lengths 4, 1, 0 and 6.
Separate CSV and PAD checksums over 4,096 and 65,536 rows each
check that a 16-fold increase in input size adds at most 4 KiB to the
engine peak and 8 MiB to peak process memory. The checks use local files
and do not require a server.

## Input admission and cursor lifetime

Run `python3 -B scripts/check_resources.py` after installation. This check
also runs with the generated query suite. The [route table](shared-execution.md#input-admission-and-replay)
covers every current batch source and the separate text reader.

- [Batch tests](../src/engine/batch.zig) reject missing WORK backing,
  invalid offsets, partial records, bad indexes and capacity overflow.
  For SAS7BDAT and XPORT the test consumes row 11, forces both budget
  refusal and allocation failure, then reads row 22 without a rewind.
  An admitted projection starts again on the first row.
- A preloaded FIFO contains 77 and 88. After an unsupported plan, malformed
  expression, 8 KiB budget failure, unsupported ZIP device or locked DATA
  target, the verifier reads both records from the pipe. It reopens the
  prior three-row WORK member and checks its first value is still 11.
  An ordinary PAD and DSD fallback reads the complete regular file once.
- [Disk WORK handles](../tests/corpus/engine_work_handles.sas) and
  [descriptor tests](../src/dsfns.zig) exercise independent positions,
  EOF, rewind, ID reuse and the last close after internal eviction.
  The CLI tests also cover a second output name and an open reader
  through a streamed SORT replacing a cached permanent member.

SAS OnDemand 9.04.01M9P06052025 gave these results on invented values
11, 22 and 33. The [CLI check](../scripts/check_resources.py) repeats them.

| Operation | Observed result |
| --- | --- |
| FETCH on A and FETCHOBS(B,2) | Positions 1 and 2 with values 11 and 22 |
| FETCH after the last row | Return code −1, missing CUROBS and GETVARN |
| REWIND, then FETCH | Missing CUROBS until FETCH returns row 1 |
| CLOSE(A) twice, then FETCH(B) | 0, 70021 and an independent read of 33 |
| FETCH, FETCHOBS and REWIND on the closed ID | 70021 for each. The next OPEN reuses the free slot. |
| Open inside DATA, save ID with CALL SYMPUTX, then replace at the next step | The handle expires at RUN. The replacement succeeds. |
| Open with %SYSFUNC before a DATA replacement | SAS refuses output access. The original rows and reader survive. |
| CALL EXECUTE evaluates a macro FETCH while DATA and the macro both have ID 1 | The DATA reader advances from 22 to 33. The outer macro reader remains before row 1. |

These tests cover the observed DATA and macro cases. Internal eviction
is an engine test. PROC locking rules and exact SAS diagnostic wording
remain separate compatibility work.

## Session resource measurements

Set `OPENSAS_RESOURCES=1` for one stderr line at session exit. All fields
are bytes. The [WORK benchmark](../scripts/bench_work.py) adds the child
process high-water RSS from `wait4` and validates each saved result.
The paired SQL checker keeps the session counters alongside its existing
per-plan statistics whenever the executable provides them.

| Field | What is counted |
| --- | --- |
| `operator_peak` | Largest live allocation charge in an engine budget. Child allocations are already charged to their parent. |
| `peak_rss_bytes` | OS peak for the whole child process, including runtime, ordinary rows and output. SQL reports this in KiB as `rss_kib`. |
| `metadata_peak` | Largest logical size of retained table descriptors sampled at step boundaries. Includes active and retired tables, columns, descriptor strings, sort keys and WORK offsets. Excludes row payloads, allocator slack, indexes, open cursor buffers and other session state. |
| `temp_read`, `temp_written` | Bytes transferred through anonymous WORK, spill, sorting and join files, including repeated reads and overwrites. Excludes permanent inputs and outputs, filesystem caching and physical device wear. |
| `work_peak`, `work_live` | Maximum simultaneous file extents and remaining extents after cleanup. A spool moving to the library retains a single extent. Reusing an offset adds write traffic without growing the file. |

The counters overlap. Do not add them to estimate RSS. A 3,000-row
INPUT, in-place SET and SQL total read and wrote 48,000 temporary bytes
each at 128 KiB. At 8 MiB the same result stayed in memory. Both yielded
a count of 3,000 and a sum of 69,000. The three-row control gave 3 and
69, matching SAS. The larger checks use generated data.

```sh
python3 -B scripts/bench_work.py --rows 100 --mib 2
python3 -B scripts/bench_work.py --rows 100000 --mib 2
python3 -B scripts/bench_work.py --rows 262144 --mib 2
```

One Debug run of DATA, SORT and SUMMARY measured the following byte
counts. The small resident sort uses the ordinary dispatcher to reach the
budgeted sort. Both larger jobs require strict execution.

| Input rows | Operator peak | Process RSS | Metadata | Temp read | Temp written | WORK peak |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 100 | 281,270 | 16,269,312 | 1,414 | 0 | 0 | 0 |
| 100,000 | 1,133,750 | 16,367,616 | 1,441 | 17,600,000 | 13,200,000 | 12,993,024 |
| 262,144 | 1,567,758 | 16,482,304 | 1,441 | 57,671,680 | 46,137,344 | 46,133,824 |

All three runs ended with zero live WORK bytes. The largest verified
131,072 sorted rows and 997 groups. This demonstrates spilling under an
operator budget. It does not establish a hard process memory limit or
prove behavior beyond physical RAM.

For C09, keep the 30,000-row `partition_sum` case in
[the range workload](../scripts/engine_queries.py). At 256 KiB the
correlated running sum by key matched the independent window query but
read 539,755,440 temporary bytes, wrote 3,120,000 and peaked at 2,159,712
live bytes. These are logical transfers. Repeated reads may hit the OS
cache. Use the same seed 94, row count and budget to compare changes.

## CLI output checks

Run the [output checker](../scripts/check_delivery.py) from the repository
root after `zig build install`. Keep a copy of the previous C03 CLI before
rebuilding to enable the optional paired run.

```sh
python3 -B scripts/check_delivery.py
python3 -B scripts/check_delivery.py --reference path/to/c03
```

The regular engine check uses 65,536 rows. The standalone run uses a
million. Both read the large stream through a pipe and compare every byte
with fixed-width expected lines in blocks of at most 4,096 rows. Tests
include zero rows, one row and 2,047–2,049 eight-byte lines around the
16 KiB boundary. An increase of over 8 MiB from 8,192 rows fails the
check. The measured RSS includes the interpreter and output buffers.

| Output | Bytes at 1 million | C03 peak KiB | C04 at 8,192 rows, KiB | C04 at 1 million, KiB |
| --- | ---: | ---: | ---: | ---: |
| FILE PRINT | 8,000,000 | 345,936 | 13,600 | 13,600 |
| PUT to the log | 8,000,000 | 191,568 | 13,568 | 13,568 |
| SQL SELECT with heading | 8,000,016 | 34,256 | 14,736 | 14,736 |
| PUT inside one DO loop | 8,000,000 | 191,168 | 13,056 | 13,056 |

These are paired Debug runs on macOS. The first three cases require
the engine with MEMSIZE=128K on C04. C03 used the ordinary interpreter
for FILE PRINT. The DO loop checks statement scratch space without
starting another DATA iteration. The memory comparison tests output
growth and makes no claim about the size of physical RAM.

The checker also compares merged and separate destinations, including
%PUT, PUTLOG, held lines, column rewinds, titles and footnotes. Nine-byte
rows check that a plan trace cannot split a PUT line when a buffer fills
mid-record. The test closes each receiving pipe before the first write,
checks a small tail and a multi-window output, and rejects a published
DATA file or a second error. Closing the listing pipe after 16,384 correct
bytes must also leave no new table. An unavailable WORK directory must
leave a merged listing empty apart from the error.

The [delivery tests](../src/engine/delivery.zig) check
single playback and refusal to retry a failed prefix. These tests use
the previous CLI for compatibility. The corpus also checks existing SAS
9.4 examples for [column rewinds](../tests/corpus/put_col_rewind.sas),
[FILE PRINT](../tests/corpus/put_column_output.sas) and
[named array elements](../tests/corpus/put_array_named.sas). Resource
use and pipe failures are specific to the OpenSAS CLI.

For an embedded smoke test, compile WebAssembly into an isolated prefix
and load it with the WASI shim in [the web demo](../web/index.html).
In one instance, run the following program with upper bounds 5,000, 1 and
2,049 in that order. Both buffers returned exactly eight bytes per row,
including the newline, starting with `0000001` on every run.

```sas
data _null_;
  do i=1 to 5000;
    file print;
    put i z7.;
    putlog i z7.;
  end;
run;
```

## Storage fault tests

Run `zig build install gate` with Zig 0.16.0. The [fault tests](../src/storage_fault_test.zig)
copy the test runner's I/O dispatch table and intercept one selected operation.
A short transfer writes or reads three real bytes, followed by the simulated
error or end of file. No production switches, volume limits or full disks
are needed. The directory fixtures use two observations. The page test
fills one native page and the WORK test uses three eight-byte records.

| Check | Evidence required |
| --- | --- |
| Streamed SORT with a separate destination or an in-place sort | Metadata, page, count patch, sync, label and final rename faults preserve the original rows in order, the CSV and the labels. |
| Ordinary replacement | CSV and label installation faults and a failed native rename restore prior bytes, including labels scheduled for deletion. |
| New streaming DATA output | A failed final link removes newly installed labels and leaves no destination file. |
| Native reader and writer | A partial page cannot be retried or published. After a short read, a healthy read returns the same observation. |
| Disk WORK | A failed last flush accounts for 19 actual bytes before cleanup. No retry, read or install is accepted. A short read leaves the cursor unchanged and a failed materialization leaves the file usable. Final live bytes and budget charges are zero. |

The directory test injects 15 failures. Each must produce one error,
preserve the old member and both companions byte for byte, retain the
same rows in an open reader and a fresh reader, and leave no scratch
files. The control sorts the new rows, replaces the labels and retires
the stale CSV. These are OpenSAS storage invariants. They do not test
power loss or simultaneous writers. See [publication limits](shared-execution.md#storage-failure-handling).

A three-row control used keys 1, 2, 1 and IDs 3, 2, 1. The DATA step,
in-place SORT, ordered SQL SELECT and SUMMARY all used native output at
MEMSIZE=1M with the engine required. A fresh process read totals 4 and 2
and the sorted IDs 1, 2, 3 with label `Value`. Output and directory entries
matched C04. The largest file in that check was 24,576 bytes.

## Permanent table replacement

Run `zig build install gate` and then
`python3 -B scripts/check_engine.py --seed 94 --verify-only`.
The [permanent table check](../scripts/check_replacement.py) also runs
separately with `python3 -B scripts/check_replacement.py`. Its comparison
cases use at most two observations per input. It compares the ordinary interpreter
and strict native plans at MEMSIZE=128K for DATA, SORT, MEANS, SUMMARY,
SQL SELECT and SQL GROUP BY. It also checks a zero-row replacement.
Each comparison reopens the output in a new process, compares printed
rows and label bytes, and checks SYSLAST, SYSNOBS and, for SQL, SQLRC and
SQLOBS. Mixed-case filenames and a restricted file mode must survive.
Only streamed writes retire the old CSV.

The [two-reader fault test](../src/storage_fault_test.zig) starts with
IDs 77 and 42. One reader has consumed 77. A failed final DATA rename
restores all three files byte for byte and a fresh reader still sees
both rows. After a successful retry, the first reader continues at 42
and the second can reread both old rows. A new reader sees one row
with a four-byte character column, its new label and a formatted numeric
column. These are internal file readers. A separate CLI check uses two
librefs, closes the SAS handles and verifies that new and implicit
readers see the replacement.

An input pipe lets a competing writer change the label file, exchange
the native file for a byte-identical copy or create a previously absent
member. Each run must fail without retry or leftover files. With no pipe
writer, attempts against an indexed, encrypted, read-only or truncated
destination must fail before the input opens. An intact header with
too few physical rows must also stop publication.

In a separate in-place DATA test, files of 24,576 and 253,952 bytes
held 16 and 4,096 rows respectively. The peak operator allocation was
53,504 bytes in both runs at MEMSIZE=128K. A new process verified the
first and last transformed values and the row count. This exercises a
member larger than the configured budget on a small fixture.

### Live SAS comparison for open permanent members

The [SAS fixture](../tests/fixtures/stream_replacement.sas) combines
two programs run on SAS OnDemand 9.04.01M9P06052025. Both used a
directory under the SAS session's temporary area, assigned to two
librefs. The first program tested two readers, then one and then none.
The second used the alias alone for grouped SQL and retried unlocked.
The lock errors are intentional. The CLI comparison created the files
in a prior process so the engine read a real directory member.

| Operation | SAS and OpenSAS results |
| --- | --- |
| DATA with both handles open, or with only the alias still open | Output refused, SYSERR 1012 |
| SORT, SUMMARY and MEANS with open handles | Output refused, SYSERR 3000 |
| SQL CREATE TABLE, including grouped SELECT | Output refused, SQLRC 24 and SQLOBS 0. Grouped SQL set SYSERR 1012. |
| Fetch again after failed writes | First handle advanced from 77 to 42. Second read 77 with label Original. |
| DATA after both CLOSE calls | SYSERR 0 and two rows. Column tag had length 4 and label New label. |
| Grouped SQL after CLOSE | SQLRC 0, SQLOBS 2 and SYSERR 0 |
| Unlocked SORT, SUMMARY and MEANS | SYSERR 0, two rows and final totals ab=7 and xy=3 |

C10 reconciled VARFMT and VARINFMT with SAS. Both execution paths now
report uppercase names, including `BEST8.`. External writers and process crashes have
different [recovery limits](shared-execution.md#replacing-a-permanent-table).

## Cancellation and recovery

Run `zig build install gate` and `python3 -B scripts/check_cancel.py`.
The [CLI check](../scripts/check_cancel.py) also runs in
`scripts/check_engine.py --seed 94 --verify-only`. It uses an input
pipe to interrupt just the test process after it consumes one observation
but before EOF. Each run keeps the result of a preceding strict sort
alive in WORK. The CLI must report one error, exit 1, skip the trailing
%PUT and DATA step, release all tracked files and leave the directory
contents unchanged. A fresh invocation must then replace the target.

The macOS Debug run at MEMSIZE=128K used these small inputs. Operator
bytes are upper bounds across six repeats. WORK includes temporary runs.

| Rows | Native input bytes | Peak operator bytes | Temporary bytes written | Peak WORK bytes | Final WORK bytes |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 16 | 16,384 | 57,384 | 0 | 0 | 0 |
| 4,096 | 245,760 | 92,182 | 458,752 | 453,656 | 0 |

A separate one-row check read from a pipe into WORK, closed the writer
and switched to MEMSIZE=MAX for an indexed DO calculation. SIGINT
during that calculation produced one cancellation error, preserved the
previous permanent output and skipped a following %PUT. Indexed DO
remains outside the streaming DATA subset.

The [storage tests](../src/storage_fault_test.zig) inject a request at
specific execution points using 2,048 rows and the same operator limit.
They cover native page reads, a DATA step inside a macro loop, run
generation, a merge after at least 256 heap removals, a disk WORK flush,
WORK installation, SQL index build and probe, SQL listing publication,
output sealing and permanent replacement. They compare the original
native, CSV and label bytes, check an unrelated file and reread IDs 77
and 42 through an existing reader. A subsequent sort must succeed.
The [model tests](../src/stat/model_diagnostics_tests.zig) interrupt a
save during serialization and immediately before replacement, then
interrupt two restores. They check directory entries, old contents,
budget recovery and scoring after a successful retry.

### Live SAS cancellation comparison

Run [the three submissions](../tests/fixtures/stream_cancel.sas) in order
in one SAS Studio session. On SAS OnDemand `9.04.01M9P06052025`, pressing
Cancel during SLEEP after OUTPUT staged ID 99 stopped the submission
before its END marker. The next submission found WORK.OS07OLD with
IDs 77 and 42 in their original order. SQL then returned 3 and 7 with
SQLRC=0 and SQLOBS=2. The CLI has separate processes, so its live
interrupt test checks a permanent destination and a fresh invocation.

The source-level `RUN CANCEL;` tests did not require a signal. OpenSAS
matched these markers both with default settings and at MEMSIZE=128K.

| Step | Observed result |
| --- | --- |
| DATA | SYSERR=1, SYSLAST=WORK.OS07SRC, SYSNOBS=2. The existing target survived and a new target did not exist. |
| SORT | SYSERR=1, SYSLAST=WORK.OS07SRC, SYSNOBS=-1. The old rows survived. A new WORK OUT= existed with no rows or columns. |
| SUMMARY and MEANS | SYSERR=1, SYSCC=1, SYSNOBS=-1. SUMMARY created an empty WORK descriptor. MEANS preserved the old rows. |
| SQL CREATE TABLE followed by RUN CANCEL | SYSERR=0, SQLRC=0, SQLOBS=2. The new table existed. |

Only these WORK examples were compared with live SAS. The file ownership,
diagnostic, memory and model tests exercise OpenSAS internals. Interrupt
latency and behavior after a second interrupt are outside these checks.

## Wide row and schema checks

Run `python3 -B scripts/check_wide.py` after building the CLI. The
[checker](../scripts/check_wide.py) also runs during engine verification.
It uses at most six observations per input. The largest native input in
this run was 448 KiB. The tests vary the operator budget and record shape
independently of the observation count.

On the 64-bit build the [scan tests](../src/engine/batch.zig) fit one
32,767-byte value in 32,799 bytes including the selection index and
column arrays. One byte less failed before allocation. At 38,920 bytes,
256 fields of 128 bytes fit. Field 257 needed another 152 bytes. A short
output buffer left the next row available. The [WORK tests](../src/engine/work.zig)
also exercise a first row that cannot fit and a packed table whose expanded
cells require disk storage.

The following measurements use the native CLI. The INFILE cases have a
numeric ID, default record length and WORK output. The checker measures
the fixed overhead on each build before testing the adjacent boundaries.

| Case | Result |
| --- | --- |
| 64 KiB, one character field | 15,837 bytes filled the allowance. 15,838 failed. |
| 64 KiB, fields of 128 bytes | 110 fields fit. Field 111 failed. |
| Same 12,808 packed bytes per record | Two columns peaked at 62,499 bytes and 101 at 64,083. Each additional output name reference cost 16 bytes. |
| 96 KiB, UPCASE on the second record | The short first value fit. The long second value failed on iteration 2. The old WORK table retained three rows and first ID 11. At 192 KiB the last byte became Z. |
| 192 KiB, copy the three reference rows to WORK | C07 refused the batch. C08 took one row per batch, peaked at 115,042 bytes and wrote 98,325 temporary bytes. |
| 512 KiB, native to disk WORK and back | The operator peaked at 426,240 bytes and read and wrote 98,325 temporary bytes each. The reopened table retained the Boundary label, declared width, final byte and IDs. |
| 1 MiB, 257 columns | SORT and a two-column SQL projection peaked at 770,748 bytes. Sorting six rows in reverse order required a merge and peaked at 820,194 bytes. The runs and WORK each wrote 196,656 bytes. The next DATA step read the disk member in order. |

Both 64 KiB boundary refusals left the sentinel bytes in a pipe and
preserved the prior WORK member. Both succeeded at 128 KiB. A separate
refusal with a permanent output left the original files byte-for-byte
unchanged. The bounded operations require the shared engine. Fixture
creation and some queries that inspect the results use ordinary execution.
The resource checks require zero live temporary bytes at exit.

### Live SAS width comparison

Run [stream_wide.sas](../tests/fixtures/stream_wide.sas) in scratch WORK.
The last declaration is an intentional error. SAS OnDemand
9.04.01M9P06052025 accepted a character length of 32,767. After a DATA
step copy, LENGTHN returned 32,767, 1 and 0 for a full value ending in Z,
a padded B and a blank. VLENGTH stayed 32,767 and the following IDs printed
as 77, 42 and A (special missing .A). A second member contained 256
character variables of length 128 and a numeric ID. The first and last
fields held A and Z, the middle field was missing and NVARS returned 257.

OpenSAS matched those markers after normalizing spaces around blank PUT
values. SAS rejected 32,768 with error 353-185 and warned of an incomplete
empty member. OpenSAS rejects the declaration during parsing. The check
requires the offending width and limit in its diagnostic. It does not
compare error numbers or creation of an incomplete table. The memory
thresholds and native writer limits above are specific to OpenSAS.

## Projected input reuse

Run `python3 -B scripts/check_reuse.py` with the current CLI installed.
For a comparison add `--reference PATH` pointing to the C08 executable.
The [checker](../scripts/check_reuse.py) also runs as part of engine
verification. It requires the bounded route for the SQL tests and checks
that live temporary file bytes return to zero. Largest new native input
in the reference run was 472 KiB.

### Live SAS reuse comparison

[The five-row WORK program](../tests/fixtures/stream_reuse.sas) ran in
SAS OnDemand 9.04.01M9P06052025. OpenSAS matched all 31 output lines at
128 KiB and 8 MiB, ignoring trailing blanks in the log. The chained left
joins produced eight rows, including a match on a missing key and blank
values for unmatched right rows. The views with different aliases and
the two membership tests each produced five rows. UNION ALL kept all
ten occurrences, including both missing keys. The filtered arms returned
IDs 1, 3 and 5 and ran separately. SAS supplies the expected results.
The reuse decisions and I/O measurements come from OpenSAS.

### Temporary I/O and replay counts

Three jobs at 128 KiB each read a pipe once into 600 sorted WORK records
of 72 bytes. All temporary reads were whole passes of 43,200 bytes.
The joins used an empty left input to isolate index preparation from
lookup reads. The set operation still had to read both logical arms.
The totals include creating the source and writing the WORK result.

| Job | C08 passes | C09 passes | C08 bytes written | C09 bytes written |
| --- | ---: | ---: | ---: | ---: |
| Repeated right input | 2 | 1 | 43,200 | 43,200 |
| Repeated view and right index | 4 | 2 | 129,600 | 86,400 |
| UNION ALL | 4 | 3 | 216,000 | 172,800 |
| Total | 10 | 6 | 388,800 | 302,400 |

Separate queries used 1,025 generated rows, seed 94, with every output
cell compared to SQLite at 256 KiB and 8 MiB. The table reports temporary
traffic at 256 KiB. It excludes permanent input and output and measures
bytes requested through the engine, independent of OS disk caching.

| Query | C08 writes | C09 writes | C08 reads | C09 reads |
| --- | ---: | ---: | ---: | ---: |
| Two aliases of a right table | 434,600 | 287,000 | 473,696 | 327,320 |
| Two inline views | 287,000 | 213,200 | 360,800 | 360,800 |
| IN and NOT IN | 393,600 | 196,800 | 1,938,304 | 154,048 |
| UNION ALL | 295,200 | 221,400 | 295,200 | 295,200 |
| Total | 1,410,400 | 918,400 | 3,068,000 | 1,137,368 |

At 2,050 rows the partitioned running sum took 2,050 indexed shortcuts
in both builds. Temporary reads fell from 7,355,040 to 3,291,360 bytes.
Both wrote 49,200 bytes. The operator peak rose from 162,114 to 162,162
bytes. This case benefits from keeping several boundary pages in the
existing buffer. It has no duplicate projection to eliminate.

The first implementation searched page tags on every access. Keeping the
active page position lets consecutive rows bypass that search. In a
separate 4,097-row comparison at 256 KiB, seed 94, the median of five
alternating Debug runs for the running sum was 47.54 ms on C08, 49.25 ms
with the initial page search and 46.44 ms with the shortcut. Both C09
versions read 13,215,392 temporary bytes against 27,803,432 on C08. The
bounded maximum query read 262,208 bytes against 12,308,560. Times
describe these runs only. On the existing 30,000-row running sum at
256 KiB, temporary reads went from 539,755,440 to 307,953,600 bytes and
writes stayed at 3,120,000. The engine still revisits index pages for
different partitions.

Controls vary filters, duplicate column positions, correlated bounds,
source members and join keys. Add `--permutations 3309` to generate
30 pairs of projections at 7, 513 and 1,031 rows. Across both budgets,
all 60 outputs matched SQLite. The 30 matching cases reused their inputs
and all 30 swapped column orders ran separately.
Replacing the WORK table between statements
changes the output from two copies of ID 77 to two copies of ID 42.
[Reader tests](../src/engine/join.zig) cover empty, resident and spilled
inputs, borrowed strings, page eviction, incomplete writes and final
ownership. [Cancellation tests](../src/storage_fault_test.zig) interrupt
a spilled chained join and check the old output and all companion files.

## Metadata round trips

Run `python3 -B scripts/check_metadata.py` after the build. The standard
engine checker also runs these checks with its chosen seed.

The [four-row fixture](../tests/fixtures/stream_metadata.sas) uses an
ascending group, a descending four-byte number, a duplicate key, a
missing value and a label containing `é`. SAS OnDemand
`9.04.01M9P06052025` supplied 31 OPEN and CONTENTS lines for the sorted
table, a DATA step copy, removal of the second key and two SQL projections.
[The checker](../scripts/check_metadata.py) normalizes spaces around
empty fields, then compares those lines and the four ordered rows in
ordinary and strict 128 KiB runs. The strict run starts with a native file
and restores ordinary execution for the inspection steps.

A second live check used the 24,576-byte native file written by bounded
OpenSAS SORT. A temporary SAS program reconstructed the file from nonzero
byte ranges in WORK and read it with OPEN, CONTENTS and SET. SAS returned
all four values of `amt` in order (6, 5, 7, 23), the member label
`Portfolio`, the label `Café name`, UTF-8, the original formats and
informats, and signed ranks 1 and −2. There were no warnings or errors.
The regression checks reopen native files in fresh processes after
removing the test directory's CSV and label companions.

| Case | Expected result |
| --- | --- |
| Disk WORK at 128 KiB | 640 rows occupy 17,920 bytes. A macro OPEN reads the descriptor before SQL scans WORK. A fresh process checks the renamed columns and every row in the native result. No live WORK handles remain. |
| Generated output options | 36 combinations per seed vary direction, key order, optional DROP and RENAME. Ordinary and streamed SORT must agree with an independent prefix calculation. |
| 130 keys | Only rank 1 through 127 appear in CONTENTS. The final key still distinguishes and orders two rows during NODUPKEY. |
| Duplicate flags | A native reopen distinguishes NODUPKEY from NODUPREC. Dropping a sort key removes the uniqueness claim. |
| Native encoding byte | SAS reported 20 for UTF-8, 29 for Latin-1 and 62 for Windows Latin-1. Legacy tests use ASCII-only data and check the tags. They do not exercise transcoding. |

A separate SAS PROC COPY test opened V5 using sequential mode `IS`.
SAS warned that it could not copy SORTEDBY and reported encoding
`Default`. For numeric lengths 3 through 8 the reader exposed 4, 5, 6,
7, 8 and 8. The short fields on disk retained their original lengths.
SAS also read all four rows directly from a 1,360-byte OpenSAS export.
The first export exposed lowercase format names in SAS. After correcting
the NAMESTR fields, SAS reported `$CHAR12.`, `Z4.`, `DOLLAR10.2` and
`COMMA8.` with no warnings or errors.
OpenSAS checks the V5 result both with a same-named WORK table present
and in a fresh process. A strict V5 scan then sorts those rows to WORK.
SAS uppercased the V5 variable names. The existing OpenSAS writer
preserves spelling. These checks compare metadata and values within
the [supported formats](shared-execution.md#metadata-round-trips).

## Query coverage

The pattern comes from [DuckDB query verification](https://duckdb.org/docs/2.0/dev/sqllogictest/intro#query-verification). Each small query runs on the shared engine with 8 MiB and 256 KiB. Compatible cases also run in the ordinary interpreter. The checker requires the requested plan, checks SQLRC and SQLOBS, decodes the output file, and compares column types, row counts, values and order against SQLite. All projected columns participate in tie breaking where needed. The checker handles both mixed metadata/data pages and separate data pages.

The [generator](../scripts/engine_queries.py) composes projections, DISTINCT, zero to three joins, compound predicates, grouping by expressions or positions, hidden aggregates in HAVING, CALCULATED aliases and mixed sort directions. The seed also varies input cardinality, skew and missing-value frequency. Generated statements include correlated EXISTS with distinct counts and a remerge that selects all tied maxima. The default includes 32 generated statements and 36 fixed cases at the seed-selected size, plus 58 fixed combinations and four generated range queries on 101 rows. The small input keeps the cost of the ordinary interpreter’s repeated scans manageable.

The same seed produces additional CALCULATED expressions over 1,025 rows.
The checker compares projected values, detail HAVING, alias shadowing,
EXISTS filters, nested group keys and ordering with equivalent SQLite
queries. Window counts provide an independent reference for remerge.
Python's statistics library checks DISTINCT dispersion on empty, missing,
singleton and mixed groups, both directly and through the summary spool.
A separate 8,193-row case must write to disk under the 256 KiB limit.
Only these numeric comparisons allow a tolerance of 1e-11. The tests
also require a diagnostic for invalid or forward references.

SAS 9.4 M9 (`9.04.01M9P06052025`) confirmed that `x as f` accepts
`where f=2` and rejects `where calculated f=2`. With `x+0 as f` the
CALCULATED predicate succeeds. The same release remerged both
`group by calculated f+0` and `group by mod(calculated f,3)` when
selecting the calculated value alongside the count. See the
[rename fixture](../tests/corpus/sql_calculated_rename.sas).

| OpenSAS case | DuckDB source and adaptation |
|---|---|
| `group_expression` | [Grouped aggregate SQL test](https://github.com/duckdb/duckdb/blob/main/test/sql/aggregate/group/test_group_by.test) with a sum, a sum of an expression and a mean |
| `tpch_q1`, `tpch_q3` | [Q1](https://github.com/duckdb/duckdb/blob/main/extension/tpch/dbgen/queries/q01.sql) and [Q3](https://github.com/duckdb/duckdb/blob/main/extension/tpch/dbgen/queries/q03.sql) use synthetic prices, numeric day cutoffs and exact binary fractions. Q3 checks the complete sorted three-table result without LIMIT. |
| `two_strings`, `large_values` | [Two string keys](https://github.com/duckdb/duckdb/blob/main/benchmark/micro/aggregate/group_two_string_dictionaries.benchmark) and [many groups](https://github.com/duckdb/duckdb/blob/main/benchmark/micro/groupby-parallel/many_groups_large_values_small.benchmark) use padded 64-byte columns and large exactly representable values |
| `key_holes`, `filter_only` | [Two-key join with holes](https://github.com/duckdb/duckdb/blob/main/benchmark/micro/pushdown/multi_key_join_filter_holes.benchmark) checks an empty result from disjoint odd/even keys. [Filter-only column](https://github.com/duckdb/duckdb/blob/main/benchmark/micro/filter/native_filter_only_column.benchmark) uses grouped sums and omits the predicate column. |
| `h2o_string`, `h2o_means`, `h2o_six`, `h2o_left` | [H2O workloads](https://duckdb.org/2023/04/14/h2oai) cover character groups, three means, six mixed keys with one group per row and an expanding left join |
| `expanded`, `distinct_sort` | OpenSAS combinations of repeated join keys, HAVING, DISTINCT and external ordering |
| `distinct_counts`, `nested_in`, `scalar_lookup` | Multiple distinct arguments, nested membership through an inline view, correlated counts and missing matches |
| `remerge`, `joined_remerge` | Summary statistics attached to detail rows, including expanded and unmatched rows from a left join |
| `range_count`, `case_exists`, `anti_having`, `lookup_join` | Prepared correlated counts, conditional existence, grouped anti-joins and a joined child with a range. Each timing run requires a reusable index and exactly 8,193 child calls. |
| `mixed_on`, `set_groups` | Left join with an additional predicate and a UNION ALL of two grouped projections |
| `less_count`, `range_avg`, `bounded_max`, `partition_sum`, `greater_exists` | Strict range counts, cumulative averages, moving maxima, partitioned running totals and an existence check |

The remaining 18 original fixed cases cover related boundary conditions such as empty input, character lookup, multiple correlation keys, scalar HAVING and tied maxima. For SAS remerging the checker uses an explicit join, window or scalar expression in SQLite. The trace must confirm remerging and the expected number of nested blocks. Three 30,000-row spill checks cover multiple distinct counts remerged across many groups, indexed character lookups and a combined EXISTS, distinct count and scalar HAVING. Separate failure checks verify that scalar cardinality errors and an unwritable child spill leave no partial result.

These adaptations use the common SQL subset. They do not produce official TPC-H scores or require DuckDB. SQLite reads the same generated inputs. Comparison maps ordinary numeric missing to NULL and a missing character result to a SAS blank and uses only present join keys, exact arithmetic inputs and compatible predicates. The separate [SAS checks](../scripts/check_group_query.py) include special missing values, blank strings, RIGHT and FULL joins, equivalent rewrites, forced spill and a failed write. A 30,000-row case checks native output independently in Python. SAS 9.4 remains the reference for SAS behaviour.

The small suite checks 30 fixed statements and four randomized range queries through the ordinary interpreter and both shared plans. Another 28 cases use SQLite as the sole reference for both shared plans, including correlated HAVING, expression membership and a UNION inside IN. The full outer join reference needs SQLite 3.39 or newer. Additional checks run 30,000 rows through a compound query and a correlated range count. The latter compares peak process memory for 4,096 and 30,000 executions over the same indexed inputs. An increase over 8 MiB fails the check. The Zig tests include exact SAS 9.4 M9 results for four queries.

The new 22 cases include subqueries in ON and ORDER BY, dependent branches of set operations, ties, reversed comparisons and arithmetic bounds. Five 30,000-row cases require a disk-backed range index and compare results against SQLite windows or equivalent expressions. The four summary queries require one direct result per outer row. A separate five-statement chain compares the complete printed listing with ordinary execution and rejects any fallback.

## Performance policy

The 13 original, five nested, six complex and five range workloads in the table are timed for regression comparison. They use 8,193 input rows, seed 94, 256 KiB of engine memory (512 KiB for six keys), one warm-up and three measured runs per CLI. Use `--runs 5` for longer runs. Every timed output is checked. The elapsed time includes launching OpenSAS, reading input and writing output. Setup, reference execution and result checking are excluded.

| Metric | Relative threshold | Minimum increase |
|---|---:|---:|
| Median elapsed time | 30% | 10 ms |
| Peak process memory (RSS) | 25% | 4 MiB |
| Engine-accounted peak | 20% | 16 KiB |
| Reported temporary writes | 25% | 64 KiB |

Both thresholds must be exceeded in the same metric on two consecutive sets of samples to fail. The latter three metrics use medians of per-run readings. Temporary writes are logical join, grouping, intermediate staging, nested query, distinct count, remerge and ordering bytes. Process RSS includes runtime overhead. A wrong answer, fallback, exceeded engine limit or missed required spill fails immediately.

The first successful local run establishes `zig-out/engine-check/baseline-Debug.json` for the default build. Later runs leave it untouched. Inspect `zig-out/engine-check/last-run.json` for raw timings, retries, metrics and failures. Keep the build mode, machine and load comparable. The nested, complex and range suites have separate baselines and reports prefixed with `nested-`, `complex-` and `range-`. Use `--baseline FILE` to require an existing snapshot for the original 13 workloads alone. Use `--record` only after reviewing a deliberate change. A changed workload, platform or build mode cannot silently reuse a mismatched snapshot.

For a direct comparison pass `--reference PATH` to an earlier compatible CLI built with the same options. The checker alternates both executables on identical inputs. The CI workflow builds the first parent if it contains the grouped engine. For a pull request merge this is the base revision. If the parent predates the nested engine, CI uses `--reference-core-only` to pair the original workloads and measure the new ones separately. A parent with nested queries but no compound engine uses `--reference-nested-only` for the first 18 workloads. A parent with compound SQL but no range index uses `--reference-complex-only` for the first 24 workloads. When the parent predates the engine, CI checks outputs and resource limits and reports that no earlier timings were compared.

## Shared statistical execution

Run `zig build stat-check` to check statistical input, grouping and fitting.
It also runs as part of `zig build engine-check`. Use
`zig build stat-check -Dstat-seed=2027` to vary the generated rows.
The default statistical seed is 94 and is independent of the SQL seed.

The [test driver](../tests/stat_cases.zig) sends six columns through
the existing batch scanner at 256 KiB and 8 MiB. The fixtures cover
resident rows, disk-backed WORK and native SAS files. The independent
[Python reference](../scripts/test_stat_cases.py) compares physical
observation numbers, consecutive BY groups, global CLASS membership,
truncated frequencies, separate weights and per-level frequency totals.
The generator keeps both sides of selected batch boundaries eligible.
A mismatch in these reader checks triggers row deletion to isolate a smaller failing case.
The checker prints a replay command and saves the rows under
`.zig-cache/stat-failure-<seed>-<kib>.txt`. Each line gives the BY key,
CLASS key, x, y, frequency and weight. A dot denotes a missing value.

### Contracts for a future procedure

- Open [stat_stream.Reader](../src/stat/stream.zig) with the shared budget,
  a stable source and a column projection. Roles, filter and missing-value
  masks use positions in the projection. Source numbers are one-based,
  before scan filtering. The reader borrows the source and plan lists.
  Copy any observation values needed after the next pull.
- Use `nextSelected` when all calculations need the same observations.
  For different variable pairs, call `next` once and apply
  [Observation.select](../src/stat/data_selection.zig) separately for
  each pair. A frequency of one billion needs one observation.
  The weight policy can preserve, exclude or clamp nonpositive values.
- Feed [Cursor.push](../src/stat/by_groups.zig) before or after selection
  as required by the procedure. BY groups are consecutive. An internal
  reversal inside a formatted group is allowed. When a new group starts,
  check the original key against the preceding group's first key.
  NOTSORTED allows a key to recur in a separate group.
- Feed one [Dictionary](../src/stat/class_levels.zig) per CLASS column
  and analysis scope. An ID returned by `add` records discovery order.
  Call `seal` once to establish the requested order. Rewind the same
  source and reapply the same eligibility rules to use `lookup` for
  sorted IDs. Keep the format catalog stable during both passes.
  Reset BY state on replay and release all owned state on every exit.

### Bounded CLASS storage and aggregation

Use [ClassStore.build](../src/stat/class_store.zig) once per CLASS variable
and analysis scope. Supply a projected column, row selection policy,
membership rules and ordering. The store uses up to a third of the
remaining budget for a resident dictionary. If that allowance runs out,
it releases the dictionary and replays the reader through the engine's
stable sorter. Formatted keys get a width measurement pass. A single
observation, its format scratch and the minimum merge buffers must fit.

The merge combines equal keys, preserves the first physical row and
retains the minimum internal representative. A sampled WORK index
supports lookup by key. When presentation order differs, a separate
index maps keys to ranks. GENMOD frequency ties use a compact permutation
if it fits, otherwise each Shell gap uses a sequential sort pass.
The store borrows source metadata, the selection mask and formats.
Use `lookup(value)` for a sorted rank and `level(rank)` for its label,
value, frequency and zero-based first row. Copy character data before
the next call. Release the store with `deinit`.

[Statistical reductions](../src/stat/stat_aggregate.zig) rewind the same
reader and reapply the store's selection policy. Both use the existing
[hash and sorted reduction](../src/engine/aggregate.zig). Hash pressure
discards partial state before replay. The sorted path holds one group at
a time, even when one value occurs millions of times.

- `summarize(reader, store, column, sink)` emits each rank and its
  frequency counts, missing count, total analytic weight after FREQ,
  minimum, maximum, weighted mean and centered sum of squares.
  A retained zero weight contributes to N and extrema. With no positive
  weight, the mean and centered sum of squares are missing.
- `distribution(reader, store, column, sink)` emits rank, nonmissing
  numeric value, frequency and total weight, in rank and value order.
  The caller can accumulate counts across ties without retaining rows.

### Design rows and interactions

[design.Reader](../src/stat/design_rows.zig) produces one complete case
at a time. Build CLASS stores over the same complete cases and keep them
alive until the reader closes. All column numbers are projected slots.
The reader excludes missing model inputs, frequencies below one and
nonpositive weights. It truncates positive frequencies and applies the
product of FREQ and WEIGHT when fitting. FREQ alone contributes to N.
Apply any extra procedure-specific restrictions before fitting.

Columns follow the intercept, numeric variables, CLASS indicators and
interaction terms in that order. An effect with a reference rank omits
that indicator. A null reference keeps all levels. The caller supplies
the bound factors in model order. A repeated numeric slot produces a
power. Main effects must be requested explicitly.

For example, to fit event counts in slot 3 out of trials in slot 0, with
a continuous predictor in slot 2 and a CLASS variable in slot 1, build
`levels` for slot 1, then use the following design.

```zig
const stats = sas.stat_stream;
const group = [_]stats.design.Effect{.{ .store = levels, .reference = 0 }};
var rows = try stats.design.Reader.open(&budget, &input, .{
    .response = 3,
    .trials = 0,
    .numeric = &.{2},
    .classes = &group,
    .interactions = &.{.{ .numeric = &.{2}, .classes = &group }},
});
defer rows.deinit();
var model = try stats.glm.logistic(&rows, 100);
defer model.deinit();
```

`nextSparse()` borrows sorted nonzero column/value pairs until the next
pull. Each requested term contributes at most one pair. `next()` expands
the same row into a reusable dense buffer on demand. Multi-CLASS terms
use a discovery pass and the engine's grouped reduction and WORK index.
The last CLASS factor changes fastest. Only observed nonreference
tuples receive columns. A zero numeric multiplier still establishes an
observed tuple. `blocks[i].ranks` maps an interaction offset back to the
sorted CLASS ranks without materialising the Cartesian product.

### Model fits

[glm.fit](../src/stat/stream_glm.zig) accepts a family, an iteration
limit, a relative step tolerance and a dispersion policy. The logistic
wrapper selects binomial with the logit link. Supply the event count as
the response, or omit the trials slot for binary 0/1 responses.

| Family option | Link | Response and parameters |
| --- | --- | --- |
| `.gaussian_identity` | Identity | Finite numeric response |
| `.gaussian_log` | Log | Finite numeric response, positive weighted mean for intercept initialization |
| `.poisson_identity` | Identity | Nonnegative response, strictly positive mean |
| `.gamma_inverse` | Reciprocal | Strictly positive response and linear predictor |
| `.binomial_logit` | Logit | Integer events from zero through the positive integer trial count |
| `.poisson_log` | Log | Nonnegative response |
| `.gamma_log` | Log | Strictly positive response |
| `.inverse_gaussian_log` | Log | Strictly positive response |
| `.{ .negative_binomial_log = alpha }` | Log | Integer counts, positive fixed or ML-estimated alpha, variance equal to μ + αμ² |

The [family calculations](../src/stat/glm_family.zig) supply the score,
expected information and deviance for each case. Fisher scoring replays
the reader for each trial point, halving an invalid or uphill step.
Convergence accounts for predictor scale. The logistic path checks for
complete separation and applies the resident standardized information
check for quasi-separation. A failed fit returns an error and releases
its work space. There is no partial result.

The default sparse path requires full rank. Use explicit references
with an intercept or request [ordered rank detection](#rank-deficient-generalized-linear-models). The [sparse solver](../src/stat/sparse_information.zig)
stores the diagonal and one triangle of the information matrix.
It eliminates later columns first, so a shared intercept is eliminated
last. Selected inversion provides variance estimates without allocating
the full inverse. Storage depends on design width, observed connections
between columns and any new connections created during factorization.
A dense pattern can still exhaust the budget. The matrix stays in RAM.

GLM results include coefficients, standard errors, rank, row and frequency
counts, deviance and Pearson's statistic. Grouped binomial also reports
the frequency-weighted trial total. Dispersion defaults to one. Select
`.pearson` to divide Pearson's statistic by N minus rank when residual
degrees of freedom are positive. The supplied NB2 alpha stays fixed
unless you select `.maximum_likelihood`. Release each result with `deinit`.

### Offsets and exposure

A fixed offset changes the linear predictor by a known amount. It uses
no extra coefficient or degree of freedom. To model an event count in
column 1 with a predictor in column 0 and time at risk in column 2, use

```zig
var rows = try stats.design.Reader.open(&budget, &input, .{
    .response = 1,
    .numeric = &.{0},
    .offset = .{ .exposure = 2 },
});
defer rows.deinit();
var fit = try stats.glm.fit(&rows, .{ .family = .poisson_log, .covariance = true });
defer fit.deinit();
```

Use `.linear` for an offset already on the link scale, including one
used in ordinary least squares. `.exposure` takes the natural log once
and requires a log link. A missing value excludes a training row and
yields an absent prediction. A nonpositive raw exposure returns
`InvalidExposure`. The [SAS example](../tests/fixtures/stat/stream_offsets.sas)
explicitly sets the log offset to missing for such rows.

The saved model binds the offset by name and numeric type. The
low-level `predictOffset` and `predictSparseOffset` methods take a
known contribution on the linear scale of the predictor, including
the `offset` field returned by `nextScore`. The original prediction
methods and marginal means use zero offset, equivalent to one unit of
exposure on a log link.

In the [tests](../src/stat/model_offset_tests.zig), the intercept-only
rate is 31 events divided by 9 exposure units. At x = 1, increasing
exposure from 3 to 6 doubled the predicted count and left the standard
error of the linear predictor unchanged. SAS OnDemand 9.4 M9 reported
16.9312829104 at exposure 3. R and the engine converged to 16.9312787557.
The test uses relative tolerance 3e-7 for SAS and absolute tolerance
1e-10 for the independent optimum. It checks a redundant slope and
reordered scoring columns before and after restoring the model.

### Additional links and convergence

The [GENMOD examples](../tests/fixtures/stat/stream_offsets.sas) compare
Poisson identity, Gamma reciprocal (`POWER(-1)`) and Gaussian log fits
with M9. The engine stores Gaussian variance and reciprocal Gamma shape.
GENMOD displays Gaussian standard deviation and Gamma shape. The tests
compare the displayed scales, deviance, Pearson statistics, full log
likelihood, slopes and errors with absolute tolerance 2e-6.

Poisson identity and Gamma reciprocal require a positive linear
predictor. A fit needs an admissible initial point. With an intercept,
the engine centers the fixed contribution and adjusts the starting
value if needed to keep all predictors positive. With no intercept the
initial slopes are zero, so these two links need positive offsets at
the start. Invalid trial steps trigger halving. For counts 1, 1 and
100 at x = −1, 0 and 1, the full initial step leaves the allowed
domain. The recovered slope was 33.32673267 in both engines. With
one iteration M9 warned that convergence failed. The engine returns
`NotConverged` and records `iteration_limit`.

Response intervals respect the link domain. A Poisson identity lower
limit stops at zero. For the decreasing Gamma reciprocal link the
endpoints reverse and the upper limit is infinite when the linear
interval contains zero. Residual signs follow the observed minus
predicted response. These endpoint rules have direct engine tests.

### Covariance and likelihood

GLM fitting uses Fisher scoring. Choose the information matrix for the
final coefficient covariance separately. The default `.expected` keeps
the existing standard errors. With `.observed` the engine evaluates the
negative second derivative at the accepted coefficients. Gaussian
identity, binomial logit, Gamma reciprocal and Poisson log agree under
both choices. The other families need one more sparse pass. A singular
or indefinite matrix fails the fit. With `.covariance = true`, contrasts
and prediction errors reuse the chosen factor. Leverage still uses
expected information, rebuilt on demand for noncanonical links.

```zig
var fit = try stats.glm.fit(&rows, .{
    .family = .gamma_log,
    .information = .observed,
    .dispersion = .maximum_likelihood,
    .covariance = true,
});
defer fit.deinit();
const criteria = try fit.criteria(.genmod);
try out.print("AIC {d}  BIC {d}\n", .{ criteria.aic, criteria.bic });
```

The [shared likelihood code](../src/stat/model_likelihood.zig) uses
saturated contributions and the accepted deviance. It keeps scalar
sums. ML dispersion for normal and inverse Gaussian uses deviance
divided by the frequency total. Weighted Gamma replays the stream to
solve for the shape. Gaussian least squares uses ML scale for likelihood
and residual mean square for inference. An exact fit with zero residual
variance has no finite Gaussian ML likelihood. For NB2, WEIGHT changes
the shape to weight divided by alpha. FREQ replicates an observation.

`fit.likelihood` holds the log likelihood and full log likelihood, which
includes the normalizing constants. With Pearson scaling for binomial
and Poisson, only the reported log likelihood is rescaled. The full
log likelihood still drives GENMOD's criteria. From the selected log
likelihood L, `criteria` returns −2L, AIC = −2L + 2k, corrected AIC and
BIC = −2L + k log(n). The parameter count k is the estimable rank plus
one for an ML-fitted dispersion. Fixed and Pearson scales add no penalty.

| Convention | Likelihood basis | Sample size for BIC |
| --- | --- | --- |
| `.genmod` | Full | Sum of accepted frequencies |
| `.logistic` | Unscaled binomial kernel | Frequency-weighted trials |
| `.logistic_full` | Full binomial | Frequency-weighted trials |

AICc uses the frequency total for the correction. GENMOD returns
`null` when that total is at most k + 1. LOGISTIC follows the existing
small-sample rule.

### Estimating negative-binomial dispersion

```zig
var fit = try stats.glm.fit(&rows, .{
    .family = .{ .negative_binomial_log = 0.5 },
    .dispersion = .maximum_likelihood,
    .information = .observed,
    .covariance = true,
});
defer fit.deinit();
const alpha = try fit.negativeBinomialAlpha(0.05);
var inference = try fit.inference(0.05);
defer inference.deinit();
const cov_slope_alpha = try inference.alphaCovariance(1);
```

The supplied 0.5 starts the [NB2 search](../src/stat/negative_binomial_ml.zig).
Each trial refits the regression with the current alpha, then replays
the score for log alpha. The accepted value is in
`fit.family.negative_binomial_log`. The GLM scale `fit.dispersion`
stays at one. The likelihood criteria count one additional parameter.
The interval uses log-scale Wald limits, as described for LOGNB in
the [SAS GENMOD reference](https://support.sas.com/documentation/onlinedoc/stat/131/genmod.pdf#page=76).
See [profile limits](#profile-likelihood-intervals) for the alternative calculation.

Use `.observed` to reproduce GENMOD's joint covariance. The sparse
factor keeps one extra vector to account for correlation with log
alpha. It updates coefficient errors, contrasts and scores without
forming a dense covariance matrix. The default `.expected` uses Fisher
information for the coefficients, zero cross-covariance and conditional
curvature for log alpha. The observed and expected choices can give
different standard errors.

| M9 example | Alpha | Standard error | 95% limits | Full log likelihood |
| --- | ---: | ---: | ---: | ---: |
| Unweighted | 1.100560 | 0.556091 | 0.408807 to 2.962844 | −31.857902 |
| FREQ and WEIGHT | 1.270172 | 0.583942 | 0.515865 to 3.127441 | −40.275669 |
| FREQ, WEIGHT and log exposure | 1.665311 | 0.698130 | 0.732244 to 3.787348 | −41.933210 |

The first two cases check all six covariance entries, including both
cross-covariances, before and after storage. The third also matches
an independent R fit. Repeating its rows from 384 to 1,536 in
disk-backed WORK used the same peak engine memory with a 96 KiB
budget, five-row batches and an added redundant slope.

A nonpositive dispersion score at the Poisson limit returns
`DispersionBoundary`. For 1, 2, 2, 3 with only an intercept, M9
returned alpha about 4.77e-7 and warned that convergence was
questionable. The engine leaves this fit unavailable. The last two
probes in the SAS fixture intentionally produce warnings.

### Profile likelihood intervals

Use a full-rank GLM with `.covariance = true` and keep the training
reader available. [The profile routine](../src/stat/model_profile.zig)
borrows that reader and works with one constraint at a time.

```zig
const slope = stats.profile.Parameter{ .coefficient = 1 };
const limits = try stats.profile.interval(&rows, &fit, slope, .{});
var beta: [2]f64 = undefined;
const point = try stats.profile.constrain(&rows, &fit, slope, 0, .{}, &beta);
```

Here `beta` receives the intercept and the fixed slope for a two-column
design. Pass `null` to omit it. Each replay adds the fixed contribution
to the existing offset exactly once, keeps the same observations and
refits the remaining parameters. With ML negative-binomial dispersion,
a coefficient trial re-estimates dispersion. Use `.nb_alpha` to fix
dispersion and refit the mean instead. That search uses a log scale.

The target is twice the drop in full log likelihood. Each side brackets
and bisects independently. The 95% cutoff is 3.841458820694124.
`fit_iterations` limits nuisance fitting, `max_expansions` limits
bracketing and `max_iterations` limits bisection. A missing bracket,
infeasible mean, boundary, exhausted budget or convergence failure
returns an error. No endpoint is substituted. The original fit is
unchanged. Pearson-scaled, penalized, deficient and QR fits are excluded.

[GENMOD reference fits](../tests/fixtures/stat/stream_profiles.sas) ran on
SAS OnDemand 9.04.01M9P06052025. Use the [MODEL statement's CICONV
option](https://support.sas.com/documentation/onlinedoc/stat/930/genmod.pdf#page=67)
to control precision separately from fitting. M9 gave −0.47247780 to
1.32941762 with its default endpoint stopping rule. With CICONV=1e-10
both NB2 slope limits match the engine within 1e-8 and agree with a
separate R optimization using dnbinom.

| Parameter | M9 lower | M9 upper |
| --- | ---: | ---: |
| Poisson slope with exposure | 0.16135757 | 1.11478766 |
| Poisson intercept with exposure | 0.68253638 | 1.48207321 |
| NB2 slope | −0.47249079 | 1.32943970 |
| NB2 dispersion | 0.40133048 | 3.01143107 |

### Robust and clustered covariance

[Covariance](../src/stat/model_robust.zig) accepts a retained factor,
the original training reader and k contrasts in row-major order. To
request the empirical slope variance for a model with two coefficients
and subject in projected input slot zero, use

```zig
var v: [1]f64 = undefined;
const metrics = try stats.robust.covariance(&rows, &fit, io, 0, &.{ 0, 1 }, &v);
```

Pass `null` for independent observations. The implementation solves for
each contrast once, then projects the scores in sparse row order.
Independent copies contribute FREQ times the outer product. For a subject,
sum its scores including FREQ before taking the outer product. WEIGHT
enters each score. No estimated scale or small-sample multiplier is
applied. For p design columns, the additional arrays hold k × p
directions and k × k sums. The shared grouping operator switches from
hash aggregation to external sorting under memory pressure.

This covers HC0 and CR0 with one raw numeric or fixed-width character
subject column. Missing subject keys or fewer than two subjects produce
errors. Aliased designs require estimable contrasts. Jointly estimated
NB2 dispersion and penalized fits are excluded. The [GENMOD GEE
comparison](https://support.sas.com/documentation/onlinedoc/stat/current/genmod.pdf#page=147)
uses independent working correlation. Other working correlations need
separate estimation.

On the six weighted Poisson rows, M9 reported slope 0.62736009 and
empirical SE 0.13113449 for six independent subjects, or 0.16182522
for three pairs. The [tests](../src/stat/stream_inference_tests.zig)
interleave those subjects. Repeating the example with distinct IDs
gives 7,200 rows and 3,600 subjects. A 96 KiB budget triggers a disk
spill and 8 MiB permits the hash path. Both reproduce the expected
covariance after scaling for the independent copies.

### Separation and Firth logistic fits

Ordinary logistic fitting returns `Separation` and records `.complete`
or `.quasi` in `Diagnostics.separation`. Complete separation checks
the fitted direction without a fixed offset. Quasi-separation uses
a large standardized variance to trigger a replay. The step must leave
mixed cells stationary and move at least one pure cell towards its
observed outcome without moving any cell the wrong way. This numerical
diagnostic can miss separating directions.
M9 prints warnings and may display its last estimates. The engine
withholds unconverged estimates.

```zig
var fit = try stats.glm.fit(&rows, .{
    .family = .binomial_logit,
    .firth = true,
    .covariance = true,
});
defer fit.deinit();
const criteria = try fit.criteria(.logistic);
```

[Penalized fitting](../src/stat/stream_glm.zig) adds half the log
determinant of the information to the likelihood. Each step computes
leverages with selected inverse entries and replays the design for the
adjusted score. A second sparse factor supplies the step using
leverage-adjusted counts. The line search checks the penalized
objective. Standard errors use ordinary information at the accepted
mode. The raw likelihood stays available. Both logistic criteria add
the penalty, with `.logistic_full` retaining the binomial constants.
The [LOGISTIC reference](https://support.sas.com/documentation/onlinedoc/stat/132/logistic.pdf#page=87)
and M9 examples cover the opt-in Firth fit. Use a full-rank design and
unit dispersion. Ordinary likelihood-ratio comparisons are disabled.

The complete, quasi-complete and near-separated two-cell tests match
M9 slopes 6.089044, 3.412248 and 3.691654 within 2e-6. The five-group
test checks off-diagonal leverage contributions and penalized −2 log L
of 173.05282215, or 30.27479847 with binomial constants. Its slope
agrees within 3e-6. Additional checks cover tiny weights, invalid and
singular specifications, iteration limits, saving and reloading.

### Memory as the observation count grows

The [growth test](../src/stat/stream_inference_tests.zig) writes a
four-column WORK file and scans 128 rows per batch under 96 KiB.
It fits Poisson, constrains the slope, computes an independent sandwich
and fits separated logistic data with Firth. On the test machine the
peak charged allocation was 10,698 bytes at both 4,096 and 65,536
observations. The larger 2 MiB input is over 21 times the budget.
This measurement starts after staging. It excludes process overhead
and file caches. These inputs exceeded the engine budget and fit in physical RAM.

Wider designs, fill during factorization and larger requested contrast
matrices can require more memory. A profile search can require many
read passes. Clustering can require disk space for sorting. The
[seeded checks](../scripts/test_stat_cases.py) use independent two-level
calculations at 96 KiB and 8 MiB, with randomized weights, frequencies
and subject order. These are shared engine tests. PROC wiring is tracked
separately in the [worklist](engine-roadmap.md).

### B14 to B16 timing comparison

The Debug check with seed 94 flagged wall time on all 13 initial SQL
workloads against the saved baseline. The median ratio was 1.85.
The check stopped at that group. The historical baseline remains intact.

To isolate the change, we rebuilt B13 from its saved source with Zig
0.16.0. Both binaries used the same build settings. The engine checker
warmed each executable and alternated their order using `--perf-only`
and `--reference`. The B13 medians for the same 13 cases were themselves
2.08 times historical timings at the median. Across all 29 paired
workloads, the median B16 to B13 time ratio was 1.034. No differences
crossed the confirmation thresholds. Row counts and spilled bytes
matched, and peak engine allocations differed by at most one byte.

The historical slowdown is unexplained. Check it again under stable
conditions before recording any new baseline. These timings exercise
the existing SQL paths. The statistical checks measure numerical
agreement and peak allocation separately.

### Inference and convergence

Use the same fitted coefficients and standard errors for two-sided tests
and pointwise confidence limits. For example, to test the first slope
against zero in a model with an intercept, use

```zig
const tests = try model.coefficientTests(0.05);
const slope = try tests.coefficient(1, 0);
```

The tests borrow the fit until its release. They compute the critical
value once per confidence level. Each call returns the signed statistic,
p-value and lower and upper limits. The null value affects only the
test. Aliased estimates and zero or unavailable standard errors return
null. Least squares uses Student's t with frequency total minus rank
degrees of freedom. A GLM uses the normal Wald approximation on the
linear predictor scale, including any fitted dispersion in the standard
error. These are individual coefficient tests.

Pass a pointer to a caller-owned `glm.Diagnostics` in the `diagnostics`
option for the final accepted iteration count, deviance, Pearson statistic,
scaled step and cumulative accepted step halvings. Each call clears old
values. The status distinguishes convergence, a step search failure, the
iteration limit, separation, a singular system and other errors. The
original error still propagates and failed fits release their memory.

The [existing adapters](../src/stat/design_reader.zig) retain their
rank policies. `leastSquares` uses Givens rotations followed by
[REG's ordered QR](../src/stat/reg_fit.zig) and replays the original
observations for the residual sum of squares. `poissonLog` uses
[HPGENSELECT's ordered alias screen](../src/stat/poisson_fit.zig)
before the shared GLM iterations. Both adapters still require square
dense work space for the rank calculation. The sparse Poisson option
in `glm.fit` avoids that screen for full-rank designs.

### Rank-deficient generalized linear models

Use `.rank_policy = .ordered` for GLMs with redundant predictors.
For example, the [GENMOD reference](../tests/fixtures/stat/stream_rank.sas)
includes all three group indicators, an intercept and two slopes with
`z = 2*x`. It has six coefficients but only four independent directions.

```zig
var fit = try stats.glm.fit(&rows, .{
    .family = .binomial_logit,
    .rank_policy = .ordered,
    .covariance = true,
});
defer fit.deinit();
```

The [rank calculation](../src/stat/design_reader.zig) compresses weighted
rows with Givens rotations. Scaled QR retains the first independent
columns in design order. It needs an extra pass and temporary square
matrices in the number of coefficients. The allocator enforces the
model budget. Wide, full-rank designs can keep the default sparse
path. A singular active system still returns an error.

The solver fixes redundant coefficients at zero. With covariance
enabled it records the linear relations and scales in the sparse
factor. Estimation, information criteria and tests use the fitted rank.
A contrast on the slope above must put twice its x coefficient on z.
A scoring row violating that relation has no prediction, including
after reload. A stored model can still test the group effect in the
original coding. The selection driver retains its full-rank policy.

The [tests](../src/stat/model_rank_tests.zig) compare 18 predicted
means and their linear-predictor errors with SAS OnDemand 9.4 M9,
using full CLASS coding and two reference choices. Probability and
mean tolerances allow 5e-7, standard errors 1e-7. The binomial group
Wald statistic is 5.053960174838 in the engine and in an independent
R fit using the Fisher matrix at convergence. GENMOD gave
5.053960159243 with two degrees of freedom. The individual x and z
effects have zero Type III degrees of freedom. Four further families
compare observed-information covariance and fit statistics against
models with the redundant column physically removed. The checks also
cover leverage, memory exhaustion, retry and scoring with reordered
predictors.

### Covariance, joint tests and scoring

Use `design.leastSquaresWithOptions` or `glm.fit` with
`.covariance = true` to retain the final factor. The existing fit
calls still release it by default. The [inference workspace](../src/stat/model_inference.zig)
borrows the fit and reuses a single vector for each prediction.

```zig
var fit = try stats.design.leastSquaresWithOptions(&rows, .{ .covariance = true });
defer fit.deinit();
var model = try fit.inference(0.10);
defer model.deinit();
const cov = try model.covariance(0, 1);
const joint = try model.joint(&.{ 1, 1, 0, 1 }, &.{ 1, 0.5 });
const prediction = try model.predict(&.{ 1, 1.5 });
```

For an intercept and a slope, this tests the sum of both coefficients
against 1 and the slope against 0.5 simultaneously. Supply the rows of
the contrast matrix in model column order. The test uses an F statistic
for least squares and a Wald chi-square for a GLM. Repeated restrictions
count once. Conflicting null values or non-estimable contrasts raise
errors. Workspace depends on the number of coefficients and restrictions.

Least squares retains the scaled triangular QR factor and projections
for dropped columns. Sparse fitting saves the factor values during
selected inversion and restores them in the same sparse structure.
`covariance(i,j)` solves for an entry even when the corresponding
pair is absent from the sparse pattern. `covarianceMatrix(out)`
fills a caller-owned square array in row-major order, with missing
cells for aliased coefficients. The older HPGENSELECT screen
requires full rank to retain covariance. The ordered GLM option keeps
the dependency map for deficient fits.

For a scoring pass, rewind the design reader and call `nextScore()`.
Each row retains its source number. Missing responses can be scored.
Missing predictors or previously unseen levels yield null entries.
Pass the non-null entries to `predictSparse` before reading the next row.
Scores include the linear predictor, response mean, their standard errors
and limits obtained by applying the inverse link to both endpoints.
Binomial means are event probabilities. Least squares also supplies
individual prediction limits. `predictWeighted` adjusts these for a
positive future observation weight.

### Residuals and influence

Request `.covariance = true` at fit time. The [diagnostic cursor](../src/stat/model_diagnostics.zig)
borrows that fit and the same design reader. It rewinds the reader on
open and close. Each pull returns one included physical observation,
including its original source number. FREQ never expands the stream.

```zig
var pass = try fit.diagnostics(&rows, .reg);
defer pass.deinit();
var changes: [2]f64 = undefined; // intercept and slope
while (try pass.next(&changes)) |d| {
    try out.print("{d} {d} {?d}\n", .{ d.source_number, d.residual, d.cookd });
}
const totals = try pass.summary();
```

Pass one DFBETAS slot per coefficient or pass `null` to skip the
backsolve. One workspace vector suffices for the entire replay.
The fit's factor gives the leverage and, on request, all coefficient
changes for a row. The cursor checks the identity of the training
design, row count and frequency total. A summary requires end of input.

| Mode | Deletion unit | Outputs |
| --- | --- | --- |
| `.reg` | One replicate | Residual standard error, STUDENT, RSTUDENT, PRESS residual, Cook's D, deleted MSE, DFFITS, COVRATIO and DFBETAS |
| `.logistic` | One replicate of a binary observation or event/trial group | Pearson, deviance and likelihood residuals, leverage, C, CBAR, DIFCHISQ, DIFDEV and DFBETAS |
| `.genmod` | One physical row including FREQ for leverage | Raw, Pearson, deviance and standardized residuals, leverage and Cook's D |

The GLM diagnostics use expected information and one-step changes.
Binomial predictions are probabilities and raw residuals are in event
counts. Unit leverage leaves deletion statistics undefined. Missing
scalar results are null. Aliases and unavailable changes have NaN
DFBETAS. A zero deleted variance leaves RSTUDENT and DFFITS null.
Totals include deviance, Pearson's statistic, their ratios to residual
degrees of freedom and the trace of the hat matrix. REG also supplies
root MSE, PRESS, R² and adjusted R². It uses the uncorrected sum of
squares for a model without an intercept.

### Reusing a fitted model

[Model.train](../src/stat/fitted_model.zig) keeps the fit, predictor
names, CLASS memberships, references and observed interaction cells.
It can score new data after the original reader, stores and dataset
are released. To keep an existing fit after diagnostics, close borrowed
cursors and call `stats.FittedModel.take(&rows, &fit)`. Success transfers
ownership of both arguments to the model. On failure the caller still
owns both. A training fit must have a retained factor.

```zig
var model = try stats.FittedModel.train(&budget, &training, plan, .least_squares);
defer model.deinit();
var scorer = try model.bind(&new_data, 0.05);
defer scorer.deinit();
while (try scorer.next()) |row| {
    if (row.prediction) |p| try out.print("{d} {d}\n", .{ row.source_number, p.mean });
}
```

Use `.{ .glm = .{ .family = .binomial_logit } }` for grouped logistic
regression. Bind each new stream by case-insensitive predictor name and
type. Column order may change. Response, trials, frequency and weight
columns are unnecessary for scoring. Missing, ambiguous or mistyped
predictor columns fail at bind time. Missing values, unseen levels,
unobserved interaction cells and non-estimable rows keep their source
number with a null prediction, subject to the fitted missing-level rules.

Keep the model's budget and I/O context alive. Session-only formats
require their original catalog. Cursors share single-threaded index storage.
Disk-backed lookups retain their spools until the last owner closes them.

### Saving a model across processes

```zig
// Training process
try model.save(io, dir, "risk.fit", .{});

// Later, in the scoring process
var restored = try stats.FittedModel.restore(&budget, io, dir, "risk.fit");
defer restored.deinit();
var scorer = try restored.bind(&new_data, 0.05);
defer scorer.deinit();
```

The [native file](../src/stat/model_store.zig) contains the fitted
coefficients, uncertainty factor, aliases, fit statistics and
[scoring design](../src/stat/model_store_schema.zig). It omits training
observations. A file can contain original CLASS keys, so treat it as
model data. Restore checks the version, dimensions, key order, ranks
and SHA-256 checksum. The checksum detects accidental corruption.
Version 2 added scaled dependencies for deficient GLMs. The reader
accepts versions 1 to 5. Version 3 stores offset bindings, new link
identifiers and estimated NB2 uncertainty. Older readers reject v3.
Version 4 stores the logistic Firth penalty.
Version 5 adds [frozen VALUE definitions](../src/stat/model_format.zig)
and [covariate summaries](../src/stat/model_margins.zig). It wraps the
earlier fit layout so offsets, dispersion, aliases and Firth coefficients
keep their original representation. Older readers reject version 5.
A model without either addition still uses its previous layout. The
[legacy checks](../src/stat/model_store_tests.zig) exercise versions
2 through 4 with and without the new metadata. The
[version 1 test](../src/stat/model_rank_tests.zig) reuses the equivalent
full-rank version 2 payload with its original version byte and checksum
recomputed. A legacy file without summaries still needs explicit
numeric settings for marginal means.

Only load models from trusted sources. Files are published atomically.
Specify `.{ .replace = true }` to replace an existing file. Treat saved
definitions as model data. They include unobserved keys and labels in
the referenced definitions, even when a key was absent from training.
The remaining session catalog stays out of the file.

### Stored formats and covariate summaries

The engine captures a CLASS variable's numeric or character VALUE
definition in the dictionary at construction. Training and scoring
share the indexed lookup rules for ranges, excluded endpoints, FUZZ,
special missing values, OTHER and display widths. Restoring the model
never installs a session catalog. The saved definition has precedence
over a replacement of the same name. A previously unseen raw key can
score if its formatted level was observed in training. A new formatted
level gives an absent prediction. A PICTURE or nested format dependency
still returns `SessionFormat` when saved, leaving an existing file intact.

Restored CLASS and interaction indexes can spill. The VALUE definition
and its lookup index, model coefficients, covariance factor and numeric
summaries need to fit the budget. Capturing covariate summaries requires
one additional replay of the training source for numeric terms. The
accumulators scale with the number of terms and numeric factor occurrences.
They preserve the cohort of the full model for a selected subset.

```zig
// Default LS-means use each covariate product's estimation-sample mean.
var ordinary = try stats.margins.Margins.stored(&restored, null, 0.05);
defer ordinary.deinit();
// AT MEANS uses the product of the weighted predictor means.
var at_means = try stats.margins.Margins.stored(&restored, &.{}, 0.05);
defer at_means.deinit();
// Override one predictor by its original projected column number.
var at_x = try stats.margins.Margins.stored(&restored, &.{.{ .column = 1, .value = 3 }}, 0.05);
defer at_x.deinit();
```

The [SAS OnDemand fixture](../tests/fixtures/stat/stream_stored.sas)
ran on 9.04.01M9P06052025. GLM stored a two-group weighted model.
PLM restored the same two intercepts and slope with the original
catalog, with reversed labels in another catalog and with the training
catalog absent from FMTSEARCH. Predictions for 1, 2.5, 3, 4.5 and 7
were 7, 7, 17, 17 and missing. The raw values 2.5 and 4.5 were new.

| GLM and PLM calculation | Covariate | Group A | Group B | Standard error |
| --- | ---: | ---: | ---: | ---: |
| Default LS-means | 1 | 7 | 17 | 0.4237 |
| AT MEANS | 22/9 | 9.8889 | 19.8889 | 0.4953 |

The default averages the products over the 16 estimation rows with
FREQ. AT includes the row with missing response and uses FREQ times
WEIGHT. A separate character example groups A, B and the unseen C
at 3 and D and Z at 9 using a three-byte format and an excluded
upper endpoint. Zig tests also cover repeated numeric factors, partial
AT settings, corrupted lengths and failed replacement.

The [process test](../scripts/test_stat_cases.py) replaces the training
file before scoring in a fresh process. It supplies only the two
predictors in reversed order. Scores and marginal means matched at
96 KiB and 8 MiB with absent and conflicting catalogs. At 96 KiB,
544 and 8,704 disk-backed WORK rows both used 18,199 bytes of peak
engine allocation after staging. The stored file was 610 bytes in
both runs. The larger input held 417,792 bytes of numeric values.
These counts exclude process overhead, staging and OS caches. A
separate generated check uses paired errors and unequal frequencies
and weights, including excluded observations.

This is the native OpenSAS engine interface. Observation diagnostics
and empirical margins require a live reader. SAS binary item-store
interchange and procedure-specific syntax remain outside this scope.

### Choosing a model

The [selection driver](../src/stat/model_selection.zig) adds and removes
whole effects. A multi-level CLASS variable enters in one step. The
[term map](../src/stat/model_terms.zig) numbers numeric main effects,
CLASS main effects and interactions in that order, starting at zero.
The intercept is always included in selection.

```zig
var path = try stats.model_selection.select(&rows, .least_squares, .{
    .direction = .stepwise,
    .criterion = .pvalue,
    .entry = 0.05,
    .stay = 0.10,
});
defer path.deinit();
var chosen = try path.refit(&rows);
defer chosen.deinit();
try chosen.save(io, dir, "selected.fit", .{});
```

Use `.forward`, `.backward` or `.stepwise`. The result contains the
initial and final fit summaries, a Boolean mask in effect order and
each accepted change with its test statistic. The default entry
threshold is 0.50 for forward and 0.15 for stepwise. The default stay
threshold is 0.10 for backward and 0.15 for stepwise. Stepwise requires
entry at most stay and checks removals first. Ties keep the earlier
effect. Options `.aic`, `.aicc` and `.bic` require a strict decrease.
These are greedy searches. They do not enumerate all subsets.

Use `.forced` to keep specific effects. Strong hierarchy is on by
default for parents listed in the model. For example, x must enter
before x squared, and removing a parent requires removing its children
first. A forced child must have its parents in the starting model.

The [comparison code](../src/stat/model_comparison.zig) reads the full
design and remaps sparse columns for each candidate. Every candidate
keeps the complete-case mask of the full model, including FREQ, WEIGHT
and missing values in excluded predictors. The final refit keeps that
mask too. Scoring needs only the retained predictors. The engine reuses
CLASS and interaction indexes across trials. It fits one candidate at
a time and replays the source for each. The number of passes can grow
with the search. Memory depends on model width, factor fill and path
length. A failed fit or a breached safety limit returns an error.

### Hierarchy and stopping rules

The [M9 fixture](../tests/fixtures/stat/stream_selection.sas) uses
invented WORK tables. It exercises [GLMSELECT hierarchy](https://support.sas.com/documentation/onlinedoc/stat/141/glmselect.pdf#page=31)
and [LOGISTIC selection](https://support.sas.com/documentation/onlinedoc/stat/141/logistic.pdf#page=57).
The [regression tests](../src/stat/model_path_tests.zig) compare the
selected terms, grouped moves, fit statistics and training counts.

- `.include` locks a prefix in bound effect order. `.start` sets the initial
  prefix, including removable effects. `.forced` locks individual indices.
- `.policy = .none` admits any effect. With `.single`, all listed parents
  must already be present. With `.multiple`, an effect may bring its
  required parents in together or take dependent children out with it.
  The CLASS variants apply these checks to children involving CLASS
  factors. An explicit policy takes precedence over the older Boolean flag.
- `.criterion` ranks moves. `.stop` controls when to end the path.
  `.choose` picks among accepted fits including the initial model.
  `.steps` limits accepted changes successfully. Exceeding `.max_steps`
  returns `StepLimit`. Unrestricted stopping is unavailable with stepwise
  search. The default is to keep the last accepted fit.
- For LOGISTIC conventions the engine uses [score tests for entry and
  joint Wald tests for removal](../src/stat/model_logistic_selection.zig)
  on full-rank binomial logit fits. The other GLMs retain likelihood
  ratios. Least squares uses partial F tests. Candidates must be fit
  successfully, including candidates later rejected by the entry test.

On SAS OnDemand 9.04.01M9P06052025, forward GLMSELECT with SINGLE
kept only the intercept. NONE admitted x*z then x. Backward SINGLE kept
all three terms and NONE removed z. With x locked, SINGLECLASS admitted
x*z when both variables were numeric. Declaring z as CLASS required both
parents. Reversing the locked parent produced the same requirement.
LOGISTIC with MULTIPLE added three effects at once. Its interaction
coefficient was 1.386294361. The independent score statistic is 115.2
on three degrees of freedom.

### Partitions and cross-validation

[Partition masks](../src/stat/model_partition.zig) use projected numeric
role values, by default 0 for training, 1 for validation and 2 for testing.
The fold number uses the eligible training row after complete-case and
weight filters. A FREQ observation stays together. [CVMETHOD](https://support.sas.com/documentation/onlinedoc/stat/930/glmselect.pdf#page=30)
checks cover round-robin SPLIT, contiguous BLOCK and one-based numeric
INDEX. The optional seeded hash uses physical row numbers and is
engine-specific. It does not reproduce SAS random numbers.

```zig
const plan = stats.partition.Plan{
    .roles = .{ .column = 3 },
    .folds = .{ .split = 4 },
};
var selected = try stats.model_selection.select(&rows, .least_squares, .{
    .direction = .forward, .partition = plan, .stop = .none, .choose = .cv,
});
defer selected.deinit();
const held_out = try selected.assess(&rows, .testing);
```

[Validation](../src/stat/model_validation.zig) fits one fold at a time.
CVPRESS sums the held-out squared prediction errors for a fixed candidate
model. The training subset alone supplies the final fit. Validation ASE
divides weighted squared error by total mass. Grouped binomial responses
use trial-weighted event proportions. Test rows play no part in selection.
A missing training level or crossing, invalid code, empty partition or
fold that loses rank returns an error. CLASS dictionaries and the design
are fixed before fitting. Fold-specific recoding is outside this scope.

The M9 example has 16 training, 4 validation and 4 test rows.
The three columns below follow the order in the selection path.

| Measure | Intercept | Add x | Add z |
| --- | ---: | ---: | ---: |
| Training ASE | 10.05 | 1.05 | 0.05 |
| Validation ASE | 9.25 | 0.25 | 2.25 |
| Test ASE | 1601 | 1616 | 1617 |
| SPLIT(4) and INDEX(r) CVPRESS | 161.42222222 | 17.42222222 | 1.42222222 |
| BLOCK(4) CVPRESS | 285.24444444 | 64.8 | 0.8 |

Validation selected x. CV selected x and z. A separate 14-row BLOCK(4)
fit put 4, 4, 3 and 3 observations in the folds, with CVPRESS
1542.32099173553 and 30.9099346751721 before and after adding x.

### Gaussian regularization paths

[Regularization](../src/stat/model_regularization.zig) fits an explicit
descending L1 grid for a fixed nonnegative L2 penalty. The unpenalized
intercept follows the weighted means. Each training fold recomputes
centering and scaling. In coordinates scaled by the square root of the
weighted centered sum of squares, the objective adds
`L1 / sqrt(sum(FREQ) - 1) * sum(abs(b)) + L2 / 2 * sum(b*b)` to half
the weighted residual sum of squares. Zero-variance slopes stay zero.
The [GLMSELECT penalty options](https://support.sas.com/documentation/onlinedoc/stat/131/glmselect.pdf#page=37)
supply the SAS comparisons at fixed L1 values.

```zig
var path = try stats.regularization.fit(&rows, .{
    .partition = plan, .l1 = &.{ 64, 16, 4, 0 }, .l2 = 0.25, .choose = .validate,
});
defer path.deinit();
const test_loss = try path.assess(&rows, .testing);
```

The sparse solver starts each point at the previous solution. It checks
the directional curvature before accepting a step and stops on the
maximum optimality residual (KKT). It stores the selected coefficients
in input units plus scalar summaries per grid point. It never stores an
observation-length residual vector or a dense matrix of predictor pairs.
Each gradient evaluation rereads the training subset. Highly correlated
designs can require many passes and can return `NotConverged`.

The eight SAS fits check LASSO and elastic net on both orthogonal and
shifted correlated predictors. At L1=4 and L2=0.25, the latter gave
coefficients 6.38261535135, 0.93310878593 and 0.81805829087.
The [independent dense reference](../scripts/test_stat_cases.py) solves
each possible sign pattern for two predictors and checks the sparse
CLASS and numeric encodings, CV, validation and test scores. Ridge is
the L1=0 case. This API requires an intercept and Gaussian identity
response without offsets or trials. Automatic knot generation, group
penalties and PROC syntax remain outside the tested scope.

With 2,048 and 16,384 four-column WORK rows, the combined selection
and regularization test measured the same 11,917 bytes of peak engine
allocation under 96 KiB. The larger input contains 524,288 bytes of
numeric values. This measures engine allocations after staging at a
fixed width and batch size. It excludes process overhead and OS caches.
A physical-RAM stress run remains outstanding.

### B17 to B19 timing comparison

The seed 94 Debug check alternated the previous B16 executable and
the B19 build. Across 29 SQL workloads the median time ratio was 0.984.
No case crossed the regression thresholds. Output counts, spilled bytes
and peak engine allocations matched exactly. The full test suite was
running during the paired measurements. Treat this as a regression
screen. It does not measure the speed of the new model fits. The
[earlier historical timing gap](#b14-to-b16-timing-comparison) remains
unexplained and the saved baseline is unchanged.

### Whole-effect hypothesis tests

Request `.covariance = true` for the full fit. Use the original design
reader to compute a single test. The result includes numerator degrees
of freedom, the statistic, a tail probability and (for least squares)
the effect sum of squares and denominator degrees of freedom.

```zig
const sequential = try stats.effects.testEffect(&rows, &fit, .type_i, 0);
const adjusted = try stats.effects.testEffect(&rows, &fit, .type_ii, 0);
const marginal = try stats.effects.testEffect(&rows, &fit, .type_iii, 0);
```

| Test | Hypothesis | Least squares | GLM |
| --- | --- | --- | --- |
| I | Add an effect after earlier terms | Sequential F | Likelihood ratio |
| II | Adjust for terms that do not contain the effect | Partial F | Likelihood ratio |
| III | Test the estimable Type III contrasts | Joint F | Wald chi-square |

Types I and II use the full model's error mean square for the F
denominator. When the residual totals are close, an extra pass sums
squared differences of fitted values to avoid cancellation. A selection
step instead uses the larger of the two candidate models as its error
model. GLM likelihood comparisons require a fixed or ML scale. The
selection interface rejects Pearson scale and the specialized alias
screen used by HPGENSELECT.

In Type II and III containment the continuous factors must match,
including repeated powers. Thus x by group contains x, whereas x
squared does not. For group-specific slopes, Type III tests group
intercepts at x = 0 and the average slope across levels. The
[contrast builder](../src/stat/model_effects.zig) uses original CLASS
ranks, so changing the reference level preserves the hypothesis. A
stored model supports `stats.effects.storedTest(&model, index)` for
Type III. Types I and II require the training observations.

When cells are empty, an average over every level can be impossible
to estimate. The [general Type III calculation](../src/stat/model_estimable.zig)
starts with the estimable functions retained by the fit. It zeroes
the columns outside the target and its containing effects. It then
removes the part attributable solely to the containing effects.
Orthogonality is measured in full CLASS coding, even when the fit
omits a reference level. The code computes inner products from coded
columns without enumerating the Cartesian grid. It uses workspace
proportional to fitted rank times coded width. No additional training
pass is needed. Complete factorials keep the equal-cell shortcut.

This covers incomplete and disconnected tables, higher-order
interactions and fully coded nested terms. Without an intercept,
retain all CLASS main-effect levels. A reference-coded interaction
requires a parent for each omitted dimension. Ordered GLM fits reconstruct
the estimable space from the retained dependency map. An effect with no independent
contrast has zero degrees of freedom and no statistic or p-value.

### Type IV effect tests

For least squares, use `effects.testEffect(&rows, &fit, .type_iv, index)`
or `effects.storedTypeIV(&model, index)` after restore. These are shared
engine calls. PROC GLM has its own dispatch. In a complete factorial
or when no other effect contains the target, the hypothesis is the
same as Type III. See [SAS/STAT, The Four Types of Estimable Functions](https://support.sas.com/documentation/onlinedoc/stat/143/introglmest.pdf#page=17).

For a saturated two-factor table with an intercept, the
[implementation](../src/stat/model_type_iv.zig) uses the observed
interaction tuples and tests reference cells against the fitted row
space. It never builds the rectangular grid. Each connected component
compares levels with its highest ordered level over the nuisance levels
they share, with equal coefficients. When no interaction degrees of
freedom remain in a component, a spanning tree provides the comparisons.
The fit supplies their joint covariance. Workspace scales with the
observed cells, CLASS counts and contrast count times fitted width.

A non-unique test sets `non_unique`. The [SAS OnDemand program](../tests/fixtures/stat/stream_type_iv.sas)
was run on 9.4 M9 (9.04.01M9P06052025). Across its nine tables, check
all three degrees of freedom and sums of squares with four choices of
coding. Reversing the level order in cases 3 and 6 changes A's Type IV
sum of squares from 169.821429 to 205.821429. Type III stays at 235.5.
Changing the omitted reference alone leaves both tests unchanged.
The seeded statistics check also solves the joint two-contrast test
independently using weighted cell means and a two-by-two covariance
matrix at 96 KiB and 8 MiB, with one and 40 copies of the rows.

For cyclic two-way tables without a common reference slice and
saturated three-way tables, the [cell calculation](../src/stat/model_type_iv_cells.zig)
starts from one coordinate per observed cell. It removes nuisance
effects, chooses the free coefficients in CLASS order and distributes
each contrast over the slices its levels share. When none are shared,
the ordered solution compares levels through intermediate cells.
The main workspace is the square of the fitted rank plus one contrast
row per degree of freedom. The fit allocator charges that memory to
the budget. A restored model needs no training rows.

The [extended GLM program](../tests/fixtures/stat/stream_type_iv_extended.sas)
covers 29 models on SAS OnDemand 9.4 M9. The tests include the
following distinctions.

- Case 25 omits two opposite corners of a 3 × 3 × 2 table. Compare
  the E4 coefficients for A, AB and ABC as well as the joint sums of
  squares. One AB contrast has no common C level.
- Cases 31–34 include B(A), its crossing with C, and C(AB). In case 32,
  C has sums of squares 235.953459, 149.289804 and 211.168269 for
  Types II, III and IV respectively. Nested models use full coding.
  Subgroup allocations that change a nuisance effect are rejected.
- Cases 41–47 cover a single CLASS factor with estimable linear and
  quadratic slopes. In case 43 the Type IV sum of squares for X is
  0.408058. Supplying the same numbers in a separate Z column in
  case 42 gives 0.050314. SAS E4 treats a repeated X as a power.
- The generated three-way test varies weights, frequencies, cell
  counts and missing cells. It compares A and AB against an independent
  cell-mean calculation at 96 KiB and 8 MiB. Repeating the rows 40
  times must leave the tracked fit and hypothesis peak unchanged.

The general calculation requires an intercept and the full cell
interaction. Larger incomplete factorials, arbitrary nesting,
aliased slopes and generalized linear fits remain outside this
Type IV implementation.

### Estimated marginal means

[Margins](../src/stat/model_margins.zig) computes one equal-weight
CLASS margin at a time without generating a Cartesian data set. Supply
the projected column number and sorted CLASS rank for each fixed level.
Unspecified factors are averaged equally. The result exposes the
linear predictor, inverse-linked mean, standard errors and pointwise
confidence limits. Differences use the joint covariance on the link
scale with unadjusted t or normal inference.

```zig
var means = try stats.margins.Margins.init(&rows, &fit, null, 0.05);
defer means.deinit();
const first = [_]stats.margins.Level{.{ .column = 0, .rank = 0 }};
const second = [_]stats.margins.Level{.{ .column = 0, .rank = 1 }};
const estimate = try means.mean(&first);
const difference = try means.difference(&first, &second);
```

The default uses the frequency-weighted mean of each numeric product
over the estimation sample. An AT list, even an empty one, uses products
of the weighted covariate means with explicit values substituted. AT
means include otherwise eligible rows with missing responses. Use
[`Margins.stored(&model, settings, alpha)`](#stored-formats-and-covariate-summaries)
with null, an empty list or partial settings for models with saved summaries.
Empirical populations require a live reader.

### Observed margins and missing responses

```zig
var observed = try stats.margins.Margins.initWithOptions(&rows, &fit, .{
    .weighting = .observed,
    .population = .automatic,
}, 0.05);
defer observed.deinit();
const estimate = try observed.mean(&first);
```

| Weighting | Meaning |
| --- | --- |
| `.equal` | Average unspecified CLASS levels equally. |
| `.observed` | Use observed CLASS proportions. The usual numeric product rule still applies unless AT is supplied. |
| `.bylevel` | Compute the weighted design means within the requested levels. BYLEVEL overrides AT. |

The [population reader](../src/stat/model_population.zig) uses positive
truncated FREQ times positive WEIGHT for observed proportions and
within-level means. Automatic selection includes missing responses in
the empirical population. Use `.population = .estimation` to restrict
all summaries to the fitting cohort or `.predictors` to include rows
with valid predictors throughout. Neither changes the fitted model.
See [GLIMMIX observed margins](https://support.sas.com/documentation/onlinedoc/stat/132/glimmix.pdf#page=74).

For an A by B interaction with A fixed, OM uses the overall B
proportions on the main effect and the within-A proportions on the
interaction. The [M9 probes](../tests/fixtures/stat/stream_population.sas)
show that changing the scale of x squared can change estimability.
Check the discrepancy against `singular` (default 0.0001) times the
largest absolute coefficient, allowing for the intercept. Complete
the last sorted level before mapping to the chosen reference coding.
Partially fixed OM interactions currently require a two-factor CLASS
cross with matching main effects and no numeric multiplier. Other
partially fixed crosses return `UnsupportedInteraction`. A required
cell outside the fitted encoding returns `NonEstimable`.

Each empirical coefficient request replays the reader. The workspace
depends on term widths and CLASS counts. The [checks](../src/stat/model_population_tests.zig)
compare additive and crossed estimates with SAS OnDemand 9.4 M9,
including PROC MIXED and GLIMMIX, non-unit weights, frequencies and
missing responses. The additive cases use 96 KiB and 8 MiB budgets.
With five-row batches, 928 and 3,712 rows of disk-backed WORK used
identical peak engine memory for the weighted margin calculations.

### Tests and differences within slices

[Slice](../src/stat/model_slice.zig) fixes one or more dimensions of
a crossed effect and takes an ordered list of settings for the other
dimensions. For two settings of B at one level of A, use the following.

```zig
const vary = [_][]const stats.margins.Level{
    &.{.{ .column = 1, .rank = 0 }},
    &.{.{ .column = 1, .rank = 1 }},
};
var slice = try stats.Slice.init(&means, &first, &vary, null);
defer slice.deinit();
const test_result = try slice.joint();
var family = try slice.comparisons(.{ .method = .bon });
defer family.deinit();
const pair = try family.difference(0, 1);
```

The last argument inherits the model denominator when null. A positive
finite value supplies a separate denominator for the joint F test,
pointwise tests and adjusted limits. The slice borrows the parent's
workspace without changing its denominator. Directly estimable
differences form the joint test. A slice with no independent comparisons
returns a null test and an empty-family error for adjustments. Release
each family before its slice. See [GLIMMIX simple effects](https://support.sas.com/documentation/onlinedoc/stat/132/glimmix.pdf#page=78).

The same SAS program checks a 2 by 3 table, a missing cell and a
singleton. With one missing cell the first slice has one comparison
and the second has three. For the complete first slice the F statistic
is 8.277577987356. The probability changes from 0.002234972117 to
0.004803033639 when the denominator changes from 21 to 13. The Zig
tests also cover an entirely absent three-way slice.

### Simultaneous comparisons

The [comparison family](../src/stat/model_adjustments.zig) borrows a
live or restored margin table and a list of settings. Each setting
identifies a mean, including a crossed cell if several columns are
fixed. Initialize once and request individual pairs by zero-based
position. The original pointwise comparison is in `raw`. The result
also has `adjusted_p` and simultaneous `lower` and `upper` limits on
the link scale, using the table's alpha.

```zig
const Level = stats.margins.Level;
const settings = [_][]const Level{
    &.{.{ .column = 0, .rank = 0 }},
    &.{.{ .column = 0, .rank = 1 }},
    &.{.{ .column = 0, .rank = 2 }},
};
var family = try stats.adjustments.Family.init(&means, &settings, .{
    .method = .dunnett,
    .control = 0,
});
defer family.deinit();
const result = try family.difference(2, 0);
```

| Method | Family definition |
| --- | --- |
| `.none` | Pointwise t or normal comparison |
| `.bon`, `.sidak` | Bonferroni or Šidák over the estimable comparisons |
| `.scheffe` | Scheffé using the actual rank of the contrast rows |
| `.tukey` | Tukey–Kramer for all pairs among participating levels |
| `.dunnett` | Dunnett comparisons with a specified control |
| `.smm` | Studentized maximum modulus (GT2) |
| `.simulate` | Seeded simulation of the maximum standardized contrast, absolute for two-sided tests |

Comparisons default to two-sided. Specifying `control` restricts the
family to comparisons against that setting. Tukey requires a complete
set of pairs among participating levels. Dunnett first checks whether
the control differences admit an exact shared normal factor. Otherwise
it fits a single factor by least squares on off-diagonal correlations
and sets `family.dunnett_hsu` when the result is approximate.
The fallback uses a temporary square matrix of the comparison count.
Singular correlations, boundary solutions and nonconvergence return
errors. Simulation remains an explicit choice. See the
[SAS LSMEANS adjustment rules](https://support.sas.com/documentation/onlinedoc/stat/141/glm.pdf#page=32).

The [Dunnett–Hsu reference](../tests/fixtures/stat/stream_dunnett_hsu.sas)
uses PROC MIXED with unequal group sizes, a covariate and two choices
of control. On SAS 9.4 M9 the 16 adjusted probabilities agree within
1e-8 and the lower limits within 1e-5. An independent R calculation
using `lm`, BFGS and nested adaptive integration over a normal and
a chi-square variable checks the four 95% cutoffs to 1e-8. This checks
coverage under the fitted one-factor distribution.

Family construction scans candidate pairs and excludes differences
that cannot be estimated. Asking for such a pair returns
`error.NonEstimable`. Two missing individual means can still give a
valid difference if the unavailable columns cancel. An empty family
returns `error.EmptyHypothesis`. One comparison uses the pointwise test.
Single-step comparisons retain no table of pair results. Scheffé temporarily stores
an independent basis. [Simulation](../src/stat/model_simulation.zig)
uses one floating-point maximum per draw (default 10,000 draws and seed
94) and replays the same random vector for each covariance-transformed
contrast. It requires at least one draw in the nominal upper tail.

### Directional and step-down comparisons

Use `.control = i` with `.side = .upper` to test whether the treatment
exceeds the control (CONTROLU) or `.side = .lower` for the opposite
alternative (CONTROLL). The latter appears control-first in SAS.
Swapping the arguments of `difference` negates the contrast, exchanges
and negates its limits, and preserves the alternative and probability.
The unbounded end of a one-sided interval is infinite. Tukey requires
all pairs. See [SAS GLIMMIX LSMEANS](https://support.sas.com/documentation/onlinedoc/stat/151/glimmix.pdf#page=78).

Set `.stepdown = true` on an adjusted family. Bonferroni uses Holm's
rule. Šidák, SMM, Dunnett, Scheffé, Tukey and simulation update the
remaining family for each distinct score. Tests tied within floating
point tolerance leave together. A running maximum keeps the adjusted
probabilities monotone from strongest to weakest evidence. Limits use
the original simultaneous cutoff. This option retains a record per
estimable pair with nonzero standard error, charged to the model
budget. It retains no observations. Simulation reuses one maximum per
draw. Tukey combines ranges of connected groups with a common residual
scale. Scheffé uses the remaining contrast rank.

The [GLIMMIX checks](../tests/fixtures/stat/stream_control_steps.sas)
use SAS OnDemand 9.4 M9. They cover unequal sizes, both directions,
tied comparisons including zero, and an incomplete table where 10 of
36 pairs enter the adjustment. For the four unequal groups the analytic
adjusted probabilities agree within 1e-10. The one-sided Dunnett cutoff
agrees with independent numerical integration at 2.2443929393643 within
1e-9. The tested lower limits agree with SAS within 0.00015. For
simulation with seed 94 and 100,000 draws allow 0.012 in probability
and 0.1 in the limit because the random streams differ.

### Comparisons against the average

Use [Average](../src/stat/model_average.zig) for analysis of means.
Each setting contributes in inverse proportion to its estimated
variance. The engine constructs the contrast before computing its
uncertainty so it includes the covariance between the individual
mean and the average. See the [SAS analysis of means definition](https://support.sas.com/documentation/onlinedoc/stat/132/introcom.pdf#page=88).

```zig
var average = try stats.adjustments.Average.init(&means, &settings);
defer average.deinit();
const pointwise = try average.difference(0);
const nelson = try average.nelson();
const simultaneous = try nelson.difference(0);
```

Use estimable least-squares means with positive variances and residual
degrees of freedom. In the [19 GLIMMIX designs](../tests/fixtures/stat/stream_nelson.sas)
on SAS OnDemand 9.4 M9, the first four cover two to four independent
means. With two means the absolute statistics coincide. For three or
four, integrate over the direction of the standardized contrasts. The
first four designs agree within 5e-7 in adjusted probability.

For five or more means the [joint probability calculation](../src/stat/model_nelson.zig)
conditions independent normals on a zero weighted sum. Fourier inversion
evaluates the truncated density, then integration over a shared residual
scale gives the studentized probability. For 5, 6, 8 and 12 unequal
groups, 500,000 independent null draws per design gave simultaneous
coverage of 94.9694%, 95.0396%, 94.9774% and 95.0038% at nominal 95%
(R seeds 3306 plus the number of groups).

For correlated means the joint calculation uses the Dunnett factor
for differences from the first setting. Squared loading divided by
one minus squared loading gives the size relative to the first group.
Only the joint distribution uses these effective sizes. Estimates and
standard errors retain the original covariance. The result sets
`hsu` and borrows the average. Singular or unusable factors can return
an error. See [SAS analysis of means](https://support.sas.com/documentation/onlinedoc/stat/131/glm.pdf#page=98).

Two differences from M9 are important for regression checks.

- With three correlated means, one correlation identifies only the
  product of two loadings. Equal magnitudes give differences below
  0.00008 in probability and 0.0011 in cutoff in cases 33 and 34.
  For the added designs with four or more means, including reversed
  order, the corresponding tolerances are 1e-7 and 0.00005.
- In case 5 at t = 11.6373173 with 25 residual degrees of freedom, M9
  reported 1.382824e-11 pointwise and 4.949407e-8 adjusted. Five times
  the marginal probability bounds the adjusted probability above by
  6.914120e-11. Independent bivariate t integration gives a tighter
  interval of [6.89700995e-11, 6.9046254e-11] by subtracting all pair
  intersections for the lower bound and a spanning tree for the upper
  bound. The engine gives 6.897028e-11. The regression enforces both
  bounds.

### SAS reference checks

The [reference program](../tests/fixtures/stat/stream_inference.sas)
ran in SAS Studio on SAS 9.4 M9 (`9.04.01M9P06052025`). The regression
uses FREQ and WEIGHT, with one row held out by a missing response. The
logistic test fits two groups with 10 and 20 events in 30 trials each.
The Zig tests compare the shared calculations with these results.

| Reference | SAS output |
| --- | --- |
| REG covariance between intercept and slope | −0.158509861 |
| REG joint F with 2 and 4 degrees of freedom | 11.28, p = 0.0227 |
| REG predicted mean at x = 1.5 and 90% limits | 2.614864865, [1.963315856, 3.266413874] |
| REG individual 90% prediction interval | [0.557610144, 4.672119585] |
| LOGISTIC covariance between intercept and slope | −0.15 |
| LOGISTIC joint Wald chi-square with 2 degrees of freedom | 6.4060, p = 0.0406 |
| LOGISTIC probability at x = 1 and 95% limits | 0.666666667, [0.483520070, 0.810342620] |

The [diagnostic fixtures](../tests/fixtures/stat/stream_diagnostics.sas)
were run in SAS OnDemand on the same M9 release. [Regression tests](../src/stat/model_diagnostics_tests.zig)
check the weighted REG and LOGISTIC output, GENMOD residuals and
influence for all six families, and scoring after a GLM fit with a
numeric by CLASS interaction. The binomial and Poisson checks include
unequal weights and frequencies. For the first group with FREQ=2,
LOGISTIC reported leverage 2/7 and GENMOD reported 4/7. PLM predicted
11 and 6 with standard error 1.8708286934 for both. Unseen and missing
predictors yielded missing scores.

The absolute comparison tolerance for Gamma and fixed-dispersion NB2
is 0.00003 because the iterative solutions stop at slightly different
points. Those tests use the default expected information.

The [likelihood program](../tests/fixtures/stat/stream_likelihood.sas)
ran on SAS OnDemand 9.4 M9. The [model tests](../src/stat/model_store_tests.zig)
compare nine weighted GENMOD fits across six families with ODS ModelFit
and CovB. Absolute tolerances are 1e-6 for likelihood and information
criteria and 1e-7 for coefficient covariance. Two additional checks cover
Pearson-scaled binomial and Poisson likelihoods.

The grouped-binomial example has five physical rows, seven replicates
and 74 trials. GENMOD gave AIC 38.2920949490 and BIC 38.1839152471.
LOGISTIC gave AIC 155.0599304775 and SC 159.6680606639. The difference
comes from the likelihood constants and sample sizes above. With
OUTMODEL followed by INMODEL, SAS predicted 0.2436472393, 0.4952737075,
0.8496014057 and missing for the four new rows. The generated check
saves a native model in one process, overwrites the training input,
and scores in another process against these values.

The [effect fixtures](../tests/fixtures/stat/stream_effects.sas) ran
on SAS OnDemand 9.4 M9. The [tests](../src/stat/model_effects_tests.zig)
use the following results, with absolute tolerance 1e-8.

| SAS reference | Result |
| --- | --- |
| GLM, first factor, Type I / II / III sums of squares | 100.37575758 / 53.11578947 / 51.15789474 |
| GLM, adjusted means and PDIFF | 4 and 8.5, p = 0.00754253 |
| GLM, group-specific slopes at x = 3 | 4.85714286 and 12.47297297 |
| GENMOD, Poisson Type III Wald statistic for the first factor | 6.98505275 |
| GENMOD, inverse-linked LS-means | 3.46410162 and 7.74596669 |
| REG, stepwise entries and partial F statistics | x then z, 263.60746045 and 520.50982728 |

The generated weighted factorial checks compare all nine effect tests
and the two adjusted means against independent cell formulas. They
repeat 70 rows to make 4,900 observations, under 96 KiB and 8 MiB,
requiring the same peak extra engine allocation. Seed 3306 exercises
a small interaction against a large residual sum of squares.

The selection checks independently fit all eight subsets of three
predictors using weighted normal equations. They compare the order
of changes, partial F statistics and final sample size for forward,
backward and stepwise searches. Missing values in the third predictor
check that dropping it leaves the estimation sample unchanged.

The [incomplete designs and comparisons](../tests/fixtures/stat/stream_adjustments.sas)
ran on SAS OnDemand 9.4 M9. [Regression tests](../src/stat/model_adjustments_tests.zig)
compare 22 Type III sums of squares and degrees of freedom under
four coding choices, plus seven tests from four NOINT models. The
full-coded three-way test has a 256 KiB budget. A separate 4 by 3
generator checks independent weighted cell projections, pair
estimates, Scheffé rank and Šidák adjustment under 96 KiB and 8 MiB.
It requires equal peak extra memory after repeating the rows 40 times.

For the four unequal groups the SAS MIXED comparison between groups
1 and 4 gave the following adjusted probabilities. Dunnett uses
group 1 as the control. The tests check all 33 analytic p-values to
absolute tolerance 1e-10. The simulation uses different random number
generators and compares all six p-values within 0.012 at 100,000 draws.

| Method | SAS adjusted p |
| --- | --- |
| Bonferroni | 0.2614409662 |
| Šidák | 0.2345627034 |
| Scheffé | 0.2251610545 |
| Tukey–Kramer | 0.1660417927 |
| Dunnett | 0.0985446533 |
| SMM | 0.2143457910 |
| Simulation | 0.16521 |

The [quadrature](../src/stat/model_maximum.zig) integrates upper tails
and inverts them numerically. Some SAS limits differ slightly. For
example, SAS PROBMC reports coverage 0.94999082319291 at its own
95% Tukey cutoff of 2.9064667721. The engine finds 2.9065669196.
R's studentized range CDF gives 0.9500000000 there. For the selected
interval checks the tolerances are 0.0002 for Tukey, 0.0001 for
Dunnett and 0.0000002 for SMM. The tests independently check the
critical values against R integration. For the incomplete table with
five observed cells out of nine, ten comparisons contribute and the
Scheffé rank is four.

### What the tests establish

The generated checks compare 2,001 levels and a 5,001-row tie under
96 KiB and 8 MiB, covering all four orders and both frequency tie rules.
They check spill counters, weighted summaries, ordered counts, model
coefficients, standard errors, residuals and Poisson goodness of fit.
Two-by-two tables provide independent solutions from weighted margins.
The fixed-width fit must use the same peak engine allocation for 2,048
and 30,000 usable rows. These figures exclude the test fixture producer,
process overhead and operating system file caches.

[Focused tests](../src/stat/stream_tests.zig) cover formatted collisions,
truncation, special missing values, aborted output, memory rejection,
interior aliases and failed convergence. [Additional GLM tests](../src/stat/stream_glm_tests.zig)
compare logistic estimates with the resident fitter, check independent
score roots, exercise separation and verify that rescaling a predictor
does not cause premature convergence. A disk-backed interaction test uses
2,003 pairs from a 2,003 by 2,003 grid. The generated logistic test
compares all 1,025 coefficients and standard errors with cell log odds
and reciprocal counts. Under 192 KiB it requires exactly 2,049 matrix
entries and equal peak fit allocations for 1,025 and 12,300 rows.
It repeats the test with covariance, scoring and diagnostics enabled,
checking a covariance between two distinct CLASS levels, the last
level's probability, all leverages and the saturated deletion case.
Seed 2127 exercises cancellation in the reference cell of this fit.
The independent REG reference refits after deleting a single replicate
for each physical row in three weighted samples at 64 KiB and 8 MiB.
The interaction test checks a joint Wald test and every scored row against independent cell counts.
Generated Gamma, inverse Gaussian, NB2, Poisson and Gaussian fits
compare observed covariance with numerical derivatives of the full
density. The joint NB2 check differentiates all three parameters
with varying exposure, FREQ and WEIGHT. The same 360 rows use disk at
96 KiB and memory at 8 MiB. A 521-cell interaction fit is saved and
restored under 75 KiB with disk-backed lookup. Tests also exercise
truncation, damaged checksums, incompatible versions, low memory,
non-estimable rows and failed replacement of an existing file.

These checks exercise shared interfaces directly. Existing procedures
retain their current execution paths. The generated references establish
numerical and memory behaviour for the tested cases. Procedure-level
SAS 9.4 compatibility still requires comparison against SAS output.
