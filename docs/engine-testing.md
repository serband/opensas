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

## DATA step checks

The engine check also runs a WHERE filter, LAG, a conditional LAG2 and
DIF over 1,023, 1,024 and 1,025 input rows. At 256 KiB and 8 MiB it
requires the ordered plan, checks batch counts and compares every
result against independent queues. The corpus includes two identical
LAG calls at separate sites, a short character assignment and two
cursors reading an old WORK member after replacement. A 5,000-row
job breaks BY order after staging rows on disk. It must issue its
first PUT exactly once and leave the prior member unchanged.

[External INPUT checks](../scripts/check_infile.py) compare CSV rows with
Python's CSV reader and compare the SAS log with the ordinary interpreter.
The seed drives 36 combinations of record windows, delimiters, short lines,
column ranges and informats. Fixed tests cover a split CRLF, a 300,000-byte
record, character queues, an empty file, a failed WORK replacement and
both memory and disk destinations. A checksum over 4,096 and 65,536 rows
checks that a 16-fold increase in input size adds at most 4 KiB to the
engine peak and 8 MiB to peak process memory. The checks use local files
and do not require a server.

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
| `.binomial_logit` | Logit | Integer events from zero through the positive integer trial count |
| `.poisson_log` | Log | Nonnegative response |
| `.gamma_log` | Log | Strictly positive response |
| `.inverse_gaussian_log` | Log | Strictly positive response |
| `.{ .negative_binomial_log = alpha }` | Log | Integer counts, fixed positive alpha, variance equal to μ + αμ² |

The [family calculations](../src/stat/glm_family.zig) supply the score,
expected information and deviance for each case. Fisher scoring replays
the reader for each trial point, halving an invalid or uphill step.
Convergence accounts for predictor scale. The logistic path checks for
complete separation and applies the resident standardized information
check for quasi-separation. A failed fit returns an error and releases
its work space. There is no partial result.

The sparse path requires a full-rank design. Use explicit references
when including an intercept. The [sparse solver](../src/stat/sparse_information.zig)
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
degrees of freedom are positive. The NB2 alpha is supplied separately
and is held fixed. Release each result with `deinit`.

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
error. These are individual coefficient tests. Joint hypotheses and
profile likelihood intervals need additional work.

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

These checks exercise shared interfaces directly. Existing procedures
retain their current execution paths. The generated references establish
numerical and memory behaviour for the tested cases. Procedure-level
SAS 9.4 compatibility still requires comparison against SAS output.
