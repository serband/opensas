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
both memory and disk destinations. The [SAS 9.4 M9 reference](../tests/fixtures/stream_pad.sas)
checks PAD and NOPAD with fixed fields and a blank record. PAD reports
LRECL for every LENGTH= value. Reading BZ4. after two character columns
gives 1200, 0, 0 and 123. NOPAD reports lengths 4, 1, 0 and 6.
Separate CSV and PAD checksums over 4,096 and 65,536 rows each
check that a 16-fold increase in input size adds at most 4 KiB to the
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

### Covariance and likelihood

GLM fitting uses Fisher scoring. Choose the information matrix for the
final coefficient covariance separately. The default `.expected` keeps
the existing standard errors. With `.observed` the engine evaluates the
negative second derivative at the accepted coefficients. Gaussian
identity, binomial logit and Poisson log have the same curvature under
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
small-sample rule. The covariance covers the regression coefficients.
The engine does not estimate NB2 alpha or return a covariance matrix
for nuisance parameters.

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
cells for aliased coefficients. The optional Poisson alias screen
requires full rank to retain covariance.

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

Keep the model's budget, I/O context and any session format catalog
alive and unchanged. Cursors share single-threaded index storage.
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
Only load models from trusted sources. Files are published atomically.
Specify `.{ .replace = true }` to replace an existing file.

Restored CLASS and interaction indexes can spill under the new budget.
The coefficient factor still has to fit in memory. Built-in formats
are supported. Saving a CLASS effect that depends on an installed
session format returns `error.SessionFormat`. The restored model supports
scoring, covariance, contrasts and fit statistics. Run observation-level
diagnostics before releasing the training design. This is an OpenSAS
engine interface. SAS item-store interchange and PROC syntax for these
files are outside its scope.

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
length. A failed fit or a step limit returns an error.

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
requires a parent for each omitted dimension. The GLM fitter still
requires a supported full-rank design. An effect with no independent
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

A cyclic component without direct common support for its ordered
comparisons returns `UnsupportedTypeIV`. Higher-order missing cells,
nested or continuous terms with containing effects and generalized
linear fits are outside the current Type IV interface.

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

The default uses the frequency-weighted mean of each numeric product.
An AT list, including an empty one, uses products of the weighted
covariate means with any explicit values substituted. Both use the
estimation sample. The separate SAS population options for missing
responses and observed margins are outside this interface. Use
`Margins.stored(&model, settings, alpha)` with every numeric value
supplied after restore. Unobserved crossed cells cannot silently
receive the weight of an observed cell.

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
| `.simulate` | Seeded simulation of the largest absolute standardized contrast |

All comparisons are two-sided. Specifying `control` restricts the
family to comparisons against that setting. Tukey requires a complete
set of pairs among participating levels. Dunnett checks the correlation
matrix for a shared normal factor. Other correlation patterns return
`error.UnsupportedCorrelation`. Choose simulation explicitly for a
general covariance structure. The engine does not apply the Dunnett–Hsu
approximation. These APIs do not add new procedure syntax.

Family construction scans candidate pairs and excludes differences
that cannot be estimated. Asking for such a pair returns
`error.NonEstimable`. Two missing individual means can still give a
valid difference if the unavailable columns cancel. An empty family
returns `error.EmptyHypothesis`. One comparison uses the pointwise test.
The engine retains no table of pair results. Scheffé temporarily stores
an independent basis. [Simulation](../src/stat/model_simulation.zig)
uses one floating-point maximum per draw (default 10,000 draws and seed
94) and replays the same random vector for each covariance-transformed
contrast. It requires at least one draw in the nominal upper tail.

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
Generated weighted Gamma, inverse Gaussian and NB2 samples compare
observed covariance with numerical second derivatives of the full
density under two budgets. A 521-cell interaction fit is saved and
restored under 75 KiB with disk-backed lookup. Tests also exercise
truncation, damaged checksums, incompatible versions, low memory,
non-estimable rows and failed replacement of an existing file.

These checks exercise shared interfaces directly. Existing procedures
retain their current execution paths. The generated references establish
numerical and memory behaviour for the tested cases. Procedure-level
SAS 9.4 compatibility still requires comparison against SAS output.
