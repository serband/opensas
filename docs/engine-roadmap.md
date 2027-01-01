# OpenSAS engine worklist

The goal is to run SAS programs on data larger than RAM without changing their results. Start with the shared engine, prove each capability on small SAS examples and larger disk-backed inputs, then connect procedures in groups. A user-reported wrong answer, corrupt output or data loss takes priority over this queue.

## How to work the list

Work from the top. An open box means work remains on the specific check, even when the ordinary interpreter already supports the syntax. An item can be a test or an investigation. Close it only when its stated outcome is demonstrated. Record any narrower boundary next to the item. Keep the detailed [engine checks](engine-testing.md) and [execution routes](shared-execution.md) in sync with the code.

For each change, use synthetic inputs. Compare language semantics with SAS 9.4 where available. For numerical work also use an independent calculation. For execution changes require a traced strict run with a small memory limit, a larger run and failure cleanup. Include reproducible seeds and check disk traffic as well as memory. Run the build gate, supplemental corpus and relevant statistical and engine checks before handing off a batch. Keep publication separate.

### Resuming a checkpoint

Check the active branch, current commit and uncommitted files before editing. The first open box below is the next task. Read the preceding checkpoint and the corresponding section in [engine checks](engine-testing.md), then use its fixture to reproduce the existing behavior. Keep previous work intact. At the end of a batch update the boxes, results, known differences from SAS and the next concrete check. A checked box describes only the scope recorded here.

## Starting position

- **Already reachable through SAS syntax** — eligible DATA steps, SORT, SUMMARY, MEANS and SQL use shared scanning, spilled sorting and grouping, file-backed WORK and staged output. The exact supported shapes are in [shared execution](shared-execution.md). Other statements can still use ordinary execution.
- **Available to engine developers** — row selection, CLASS storage, moments, sparse interactions, least squares and six GLM families, diagnostics, likelihood, saved models, selection, Type I–III tests, selected Type IV tests and simultaneous comparisons. Most statistical PROCs still need an adapter to use them.
- **Coverage evidence** — the planning inventory has 503 procedure entries (445 names) and 3,338 callable entries (2,002 labels). Counts include different products, releases and contexts. The Base function checklist has a narrower scope. Neither inventory is a pass count. Keep Base and SAS/STAT 9.4 distinct from other products and later platforms.
- **Scope of the limits** — MEMSIZE accounts for operator allocations. Process memory, existing resident data, logging, session metadata and temporary storage need separate measurements.

## Order of work

| Phase | What success looks like |
| --- | --- |
| A · Baseline | We know what is implemented, what needs evidence and how to reproduce the first fixes. |
| B · Model calculations | Different statistical procedures can ask the same model the same question and get the same answer. |
| C · Resources | Processing more rows keeps memory within the stated limit. A failed run leaves earlier results intact. |
| D · DATA and files | More ordinary SAS programs can combine tables and read external data a record at a time. |
| E · SQL | More query combinations use disk safely, with the expected results and a visible reason for any fallback. |
| F · Shared statistics | Procedures can reuse counts, ranks, distributions, matrices and other calculations. |
| G · Functions | Values, text lengths and side effects remain correct across batches and repeated passes. |
| H · Procedures | Each procedure uses the shared calculations through familiar SAS syntax and preserves its own output. |
| J · Release checks | Every compatibility claim has an example, a SAS version and a repeatable test. |

The [statistical checks](engine-testing.md#type-iv-effect-tests) describe the first set of verified designs. The input and SQL sections below cover extensions to the [existing routes](shared-execution.md). Check these boundaries before starting a new implementation.

## 1. Establish the baseline and close two specific gaps

- [x] A01 Reconcile the 29 identified capability groups against the actual checkout. Separate working routes, engine-only code and unverified products.
- [x] A02 Build a searchable worklist linking every indexed procedure and callable to its primary capability, secondary needs, source and proposed check.
- [x] A03 Preserve the 32 cross-cutting acceptance scenarios and identify missing manual evidence separately from implementation work.
- [x] A04 Capture reproducible SAS 9.4 Type IV references for complete, incomplete and disconnected tables, including a change of level order.
- [x] A05 Implement shared least-squares Type IV tests for complete factorials or when no term contains the tested effect. Cover zero degrees of freedom and invalid requests.
- [x] A06 Construct two-factor Type IV tests for complete components, trees and incomplete components with a directly shared reference. Compare unequal cell sizes and reference choices, and report non-unique hypotheses.
- [x] A07 Exercise Type IV on reopened models and randomized weighted data under two budgets, without retaining training observations.
- [x] A08 Verify external INFILE PAD and NOPAD with short records, fixed fields, LENGTH= and EOF in SAS.
- [x] A09 Admit the verified PAD cases to the strict streaming reader. Check CRLF, empty records, no final newline, read failures and memory use.
- [x] A10 Run the complete regression checks and retain a reviewable patch for this batch.

### First checkpoint

- The [Type IV reference](../tests/fixtures/stat/stream_type_iv.sas) covers nine tables on SAS OnDemand 9.4 M9. The engine matched all three effects in each table under four coding choices. The [independent weighted check](../scripts/test_stat_cases.py) passed 53 seeds at 96 KiB and 8 MiB. PROC GLM integration is H06.
- The [padded input reference](../tests/fixtures/stream_pad.sas) covers PAD, NOPAD, BZ4., LENGTH= and END=. With the entire padded record exposed to the program, [the scaling test](../scripts/check_infile.py) held at 18,844 tracked bytes for both 4,096 and 65,536 records on the development machine. The process stayed at 13,648 KiB in that run.
- The build passed 3,615 unit tests, 12 programs, 3,837 main and 1,126 supplemental cases. Engine seed 94 matched 68 generated and fixed queries plus 62 compound and related queries. All 29 performance cases cleared the regression checks. Run the [engine checks](engine-testing.md) for current results.

## 2. Complete the shared model calculations

- [x] B01 Resolve cyclic tables with no direct comparison to the final level. Extend Type IV to higher-order missing cells. Compare A, AB and ABC hypotheses with SAS E4, including designs with no common slice.
- [x] B02 Cover explicitly nested and partly crossed effects with unequal subgroup counts. Test where Types II, III and IV differ.
- [x] B03 Check mixed continuous and categorical Type IV hypotheses, repeated powers and unequal slopes against SAS.
- [x] B04 Match Dunnett–Hsu for correlated adjusted means outside the exact shared-factor case. Compare probability and simultaneous coverage to an independent integral.
- [x] B05 Add Nelson comparisons to the average LS-mean with the correct covariance for each difference.
- [x] B06 Support one-sided control comparisons. Check direction, swapped levels and one-sided limits.
- [x] B07 Add step-down adjustments with ties and non-estimable pairs. Verify family membership and monotonicity.
- [x] B08 Add observed margins and population options for missing responses. Compare default, AT, BYLEVEL and observed weighting on the same data.
- [x] B09 Produce SLICE tests and within-slice comparison families for crossed designs. Test absent slices and multiple denominators.
- [x] B10 Extend rank-deficient GLM fitting. Preserve the mapping back to original effects for covariance, tests and saved-model scoring.
- [x] B11 Add explicit offsets and exposure handling to shared fitting and scoring. Reject invalid exposures and check held-out predictions.
- [x] B12 Compare additional family and link pairs with SAS, including boundaries, failed steps, dispersion and deviance.
- [x] B13 Estimate negative-binomial dispersion jointly. Validate parameter counts, covariance, likelihood and confidence limits.
- [x] B14 Add profile-likelihood intervals and constrained fits. Check boundary failures and nonconvergence reporting.
- [x] B15 Add robust and cluster covariance using bounded score reductions. Compare weighted and repeated subjects.
- [x] B16 Test separation diagnostics and penalized logistic fitting on separated and near-separated samples.
- [x] B17 Support explicit model hierarchy policies, forced effects and selection stopping rules across PROC conventions.
- [x] B18 Implement partition-aware selection and cross-validation. Keep folds deterministic across batch sizes and replay.
- [x] B19 Add regularization paths and validation scores. Compare dense and sparse designs and avoid retaining a row per observation.
- [x] B20 Preserve supported user formats and required covariate summaries in stored models. Test previous file versions and scoring after session restart.

### Model checkpoint

- B01–B03 cover [29 extended GLM cases](../tests/fixtures/stat/stream_type_iv_extended.sas) on SAS OnDemand 9.4 M9, including missing three-way cells, unequal nested subgroups and group-specific slopes. The [engine checks](engine-testing.md#type-iv-effect-tests) describe the supported designs and memory costs.
- B04 covers [16 Dunnett–Hsu comparisons](../tests/fixtures/stat/stream_dunnett_hsu.sas) and four independently integrated cutoffs. The exact shared-factor calculation remains available.
- B05 covers [19 Nelson designs](../tests/fixtures/stat/stream_nelson.sas) with two to twelve means, including correlated estimates and reversed level order. The three-mean approximation and an extreme five-mean tail [differ from M9](engine-testing.md#comparisons-against-the-average).
- B06–B07 cover [one-sided and step-down comparisons](../tests/fixtures/stat/stream_control_steps.sas) in GLIMMIX on SAS OnDemand 9.4 M9. These include reversed controls, ties, zero differences and 10 estimable pairs out of 36. The [comparison tests](engine-testing.md#directional-and-step-down-comparisons) check adjusted probabilities and limits.
- B08 adds [observed margins](engine-testing.md#observed-margins-and-missing-responses) and explicit missing-response populations. PROC MIXED and GLIMMIX agreed on the shared examples. Partially fixed OM crosses currently cover two CLASS factors with matching main effects.
- B09 adds [slice tests and comparison families](engine-testing.md#tests-and-differences-within-slices). The [SAS program](../tests/fixtures/stat/stream_population.sas) exercises missing cells and two denominators. A separate engine test covers an entirely absent slice.
- B10 adds [ordered GLM rank detection](engine-testing.md#rank-deficient-generalized-linear-models) and preserves the column relations in saved models. [GENMOD](../tests/fixtures/stat/stream_rank.sas) supplies logistic and Poisson reference scores. The optional QR screen requires temporary memory quadratic in model width.
- B11 adds [fixed offsets and log exposure](engine-testing.md#offsets-and-exposure) to fitting, diagnostics and scoring. The [GENMOD program](../tests/fixtures/stat/stream_offsets.sas) checks held-out counts, missing offsets and a no-offset control. The engine also checks saved models with reordered inputs.
- B12 adds [Poisson identity, Gamma reciprocal and Gaussian log](engine-testing.md#additional-links-and-convergence). The engine recovered an invalid trial step and matched SAS OnDemand 9.4 M9. A one-iteration limit failed as expected.
- B13 adds [joint NB2 dispersion estimation](engine-testing.md#estimating-negative-binomial-dispersion). The M9 checks cover FREQ, WEIGHT, exposure, log-scale Wald limits and observed covariance. At the Poisson boundary the engine returns an explicit error. M9 warned about convergence. The [randomized checks](../scripts/test_stat_cases.py) cover the full joint likelihood and covariance at two budgets.
- B14 adds [single-parameter profile limits](engine-testing.md#profile-likelihood-intervals) for full-rank GLMs. GENMOD with CICONV=1e-10 and independent R roots agree on the NB2 slope and dispersion. Failed constraints, invalid means and exhausted searches leave the accepted fit available.
- B15 adds [independent and clustered covariance](engine-testing.md#robust-and-clustered-covariance). The weighted Poisson checks match GENMOD for singleton and repeated subjects. Unsorted subjects use an external sort under memory pressure. The current scope is HC0 and CR0 with one raw subject column.
- B16 adds [separation diagnostics and Firth logistic fitting](engine-testing.md#separation-and-firth-logistic-fits). The [M9 program](../tests/fixtures/stat/stream_profiles.sas) covers complete, quasi-complete and near separation. Firth requires full rank. Saved models retain the penalty.
- B17 adds [hierarchy and stopping rules](engine-testing.md#hierarchy-and-stopping-rules), locked and removable starting effects, and joint LOGISTIC moves. The [SAS OnDemand M9 fixture](../tests/fixtures/stat/stream_selection.sas) distinguishes a purely numeric interaction from one involving a CLASS variable under SINGLECLASS.
- B18 adds [training, validation, test and cross-validation masks](engine-testing.md#partitions-and-cross-validation). M9 selected x on validation and x plus z on cross-validation. The 14-row BLOCK(4) check puts the two extra rows in the first two folds. Training must contain all declared CLASS levels and encoded crossings.
- B19 adds [Gaussian LASSO, ridge and elastic-net paths](engine-testing.md#gaussian-regularization-paths) on a supplied grid. Eight SAS LASSO and elastic-net fits and an independent dense calculation check the sparse solver. With a fixed design, peak engine allocation was 11,917 bytes for both 2,048 and 16,384 WORK rows under 96 KiB. A physical-RAM stress test remains open.
- B20 saves [numeric and character VALUE formats and covariate summaries](engine-testing.md#stored-formats-and-covariate-summaries). [SAS OnDemand M9](../tests/fixtures/stat/stream_stored.sas) gave the same predictions and LS-means with missing and conflicting catalogs. The process test restored both default and AT means. The file stayed at 610 bytes with 544 and 8,704 WORK rows. PICTURE and nested formats remain unsupported for persistence. The reader accepts versions 1 through 5.
- The [memory check](engine-testing.md#memory-as-the-observation-count-grows) measured 10,698 bytes of peak engine allocation with 4,096 and 65,536 rows under 96 KiB. The design width stayed fixed. The input exceeded the engine budget. A physical-RAM stress run remains unverified.
- These are shared engine calculations. Integrating each PROC and its output belongs to phase H.
- B20 passed 3,666 unit tests, 12 programs, 3,837 main corpus cases and 1,126 supplemental cases. The statistical suite passed 30 reference cases per seed at 94, 2127 and 3306. Stored-model weighting passed 52 additional seed runs. Seed 94 matched 130 SQL and 36 INFILE cases. The paired B19 and B20 Debug check found no confirmed regression across 29 SQL workloads.
- The B19 checkpoint passed 3,662 unit tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. Both statistical runs passed 30 reference cases each with seeds 94 and 3306. The [generated path checks](../scripts/test_stat_cases.py) passed 52 additional seed runs. Seed 94 matched 130 SQL and 36 INFILE cases. The [paired B16 and B19 timings](engine-testing.md#b17-to-b19-timing-comparison) found no confirmed regression across 29 SQL workloads.
- The B16 checkpoint passed 3,654 unit tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. Both statistical runs passed 30 reference cases each with seeds 94 and 3306. The new profile, covariance and Firth checks also passed 52 seeds (1–50, 2127 and 3306). Seed 94 matched 130 SQL and 36 INFILE cases. The saved timing baseline flagged all 13 initial SQL workloads. A fresh B13 build was also slower than those historical times. Alternating B13 and B16 showed [no confirmed regression across 29 workloads](engine-testing.md#b14-to-b16-timing-comparison). The historical slowdown remains unexplained.

### Next resource check

Begin C01 by tracing [batch input sources](../src/engine/batch.zig) and [DATA step admission](../src/engine/stream_step.zig). For each input kind record when the first row is consumed, whether rewind is available and when a destination becomes visible. Force unsupported projections and exhausted budgets before opening a sink. Verify the source position and any pre-existing output survive rejection.

## 3. Make resource and failure behavior predictable

- [ ] C01 Audit plan admission for every input kind. Reject unsupported work before consuming a one-shot source or publishing output.
- [ ] C02 Test descriptor lifetimes with two cursors, EOF, CLOSE, rewind, overwrite and eviction while another reader remains active.
- [ ] C03 Record peak operator bytes, process memory, retained metadata, temporary reads and writes and peak WORK space separately.
- [ ] C04 Bound final listing and PUT buffering. Compare exact bytes and memory on a million-row output and a failed destination.
- [ ] C05 Exercise disk-full, interrupted output and short reads through fault injection. Verify that existing tables and sidecars survive.
- [ ] C06 Extend staged replacement to existing permanent destinations. Verify two readers, replacement failure and consistent metadata.
- [ ] C07 Define query cancellation and recoverable cleanup across WORK, temporary sort runs, SQL indexes and model files.
- [ ] C08 Bound large character values and very wide schemas. Test the exact first row or column that exceeds a budget.
- [ ] C09 Reduce repeated spooling by reusing stable projected inputs. Compare total bytes written and replay counts on mixed workloads.
- [ ] C10 Preserve sort metadata, label, format, length and encoding across native, WORK and transport round trips.
- [ ] C11 Check strict execution with active OBS, FIRSTOBS and ODS settings. Emit a precise reason whenever a plan is declined.
- [ ] C12 Validate parallel execution budgets and stable tie ordering before enabling concurrent operators by default.

## 4. Extend DATA steps and external inputs

- [ ] D01 Add concatenated SET sources with different widths, IN=, END= and NOBS=. Check source order and PDV carryover.
- [ ] D02 Implement match-merge by ordered BY keys. Two left and three right rows must produce three observations for that key.
- [ ] D03 Add UPDATE and transaction semantics, including unmatched insertions and missing-value replacement rules.
- [ ] D04 Add indexed access for POINT= and KEY=. Verify duplicate-key lookup, random fetch, EOF and error status.
- [ ] D05 Support multiple named OUTPUT targets and conditional writes. Preserve independent descriptors and stage each result.
- [ ] D06 Support arrays, subscripts and loops in the bounded DATA plan. Check temporary arrays and retained values across batches.
- [ ] D07 Implement held input records and explicit record pointers. Compare @, @@, / and # across refills.
- [ ] D08 Handle multiple INPUT statements, conditional reads and mixed SET/INFILE lifetimes. Verify EOF without a partial output row.
- [ ] D09 Complete text encoding and byte order mark handling. Split a multibyte character across a transport refill.
- [ ] D10 Check PAD with DSD, delimiters and LINESIZE. Check delimiter strings, quoting, embedded record breaks and truncation against SAS before broadening DSD parsing.
- [ ] D11 Reconcile the download workflow with existing upstream work. Test DCREATE, KLOWCASE, fileref lifetime and invalid paths locally.
- [ ] D12 Stage HTTP bodies with redirect, status and length handling. A loopback disconnect must preserve an existing file.
- [ ] D13 Stream stored and deflated ZIP members. Check end-of-member length and CRC even with early OBS= termination.
- [ ] D14 Read Excel sheets through the ZIP adapter. Spill shared strings and verify dates, types, ranges and missing cells.
- [ ] D15 Exercise the complete synthetic download, ZIP, CSV and workbook flow under a strict budget, including failure recovery.
- [ ] D16 Implement bounded hash objects and iterators. Check duplicate keys, mutation during iteration and disposal.
- [ ] D17 Extend SORT to additional collations, duplicate-output routes and transport variants. Preserve input order for ties.

## 5. Finish the SQL execution routes

- [ ] E01 Generate a matrix of supported and declined query shapes. Assert trace reasons and prevent unnoticed materialization.
- [ ] E02 Expand scalar eligibility and result-width inference. Exercise CASE coercion, aliases, missing values and short character destinations.
- [ ] E03 Support formatted grouping keys and linguistic ordering. Verify blank padding, special missings, stable ties and formatted collisions.
- [ ] E04 Cover more sets, nested combinations and output options. Test column compatibility and explicit depth-limit diagnostics.
- [ ] E05 Add SELECT INTO with separators, trimming, macro scope and zero-row behavior.
- [ ] E06 Extend INSERT, UPDATE and DELETE with staged output and correct row counts. Exercise read-only libraries and failed expressions.
- [ ] E07 Handle schema changes, metadata-only statements and multi-statement recovery. Check SQLRC and SQLOBS.
- [ ] E08 Plan general correlated OR predicates. Count examined rows and compare against the current full-scan fallback.
- [ ] E09 Reduce repeated work in correlated compound queries. Measure spill bytes per invocation and verify missing-key semantics.
- [ ] E10 Improve join planning for skew, composite keys and unmatched RIGHT/FULL rows. Verify cardinalities and stable output.
- [ ] E11 Test aggregate remerge with volatile expressions and joins. Ensure a replay cannot repeat a side effect.
- [ ] E12 Stream standalone query listings and ODS tables through shared sinks. Preserve page boundaries and final status.
- [ ] E13 Scale joins, aggregates and ordered windows across increasing input sizes. Flag quadratic behavior separately from memory regressions.

## 6. Complete the reusable statistical operators

- [ ] F01 Test the reader against invalid roles, repeated rewinds, filtered physical row numbers and out-of-memory cleanup on each input kind.
- [ ] F02 Combine contiguous BY processing with global CLASS membership. Test NOTSORTED, descending, formatted collisions, missing levels and zero weights.
- [ ] F03 Add a multi-key statistical reducer with several analysis variables. Compare per-variable and complete-case missing policies.
- [ ] F04 Support CLASS combinations, WAYS, TYPES, NWAY and explicit level completion without allocating the full product.
- [ ] F05 Add stable variance, higher moments, CSS, USS and confidence limits with explicit divisor and weighting rules.
- [ ] F06 Share exact order statistics, percentile definitions, weighted quantiles and trimmed statistics using sorted runs.
- [ ] F07 Implement pairwise covariance and correlation with per-pair counts and weights. Exercise constant columns and cancellation.
- [ ] F08 Implement disk-backed crosstabs. Test structural zeros, sparse output, expected counts and ordered labels.
- [ ] F09 Add contingency inference, exact-test workspace limits and Monte Carlo alternatives with deterministic seeds.
- [ ] F10 Provide reusable rank and tie transforms. Restore original order after external sorting and verify missing-value policies.
- [ ] F11 Budget dense factorization, sparse fill and blocked matrix operations. Distinguish insufficient memory from singularity and numerical failure.
- [ ] F12 Share decomposition and spectral operations. Check reconstruction, orthogonality, degeneracy and wide-matrix limits.
- [ ] F13 Share subject-level covariance and iterative optimization. Bound a single oversized subject and verify convergence diagnostics.
- [ ] F14 Add survival risk sets, entry times, censoring, ties and strata. Test delayed entry with exact hand-calculated risk totals.
- [ ] F15 Add survey strata, clusters, replicate weights and domain state. Compare estimates and variance when a domain is empty.
- [ ] F16 Support ordered series, gaps, irregular dates, windows and rolling state. Preserve results when a series crosses a batch.
- [ ] F17 Budget distance matrices, nearest neighbors and spatial pairs. Check tiled results and reject impossible output sizes before writing.
- [ ] F18 Define reusable seed, stream and resampling contracts. Verify replicate stability after spill, replay and parallel scheduling.

## 7. Bind functions and session state consistently

- [ ] G01 Reconcile the Base function checklist against the wider callable inventory by language, arity and return type. Revisit external I/O exclusions.
- [ ] G02 Extend the expression rules with argument roles, width, purity, volatility and evaluation order. Unknown calls must remain conservative.
- [ ] G03 Test identical spellings in DATA, WHERE, SQL, grouped SQL, macro and matrix contexts. Preserve context-specific meaning.
- [ ] G04 Check missing arithmetic, special missing tags, domains, infinities and overflow across scalar and grouped paths.
- [ ] G05 Test multibyte length, indexing, case conversion, blank padding and truncation under the declared encoding.
- [ ] G06 Centralize date, time, format and informat metadata. Verify custom catalogs, formatted keys, round trips and invalid values.
- [ ] G07 Extend stateful function coverage beyond LAG and DIF. Test independent call sites, conditional evaluation and BY boundaries.
- [ ] G08 Preserve CALL argument mutation, overlapping substrings, arrays, output lengths and error behavior in bounded execution.
- [ ] G09 Verify STREAMINIT and random functions under filtering and rewind. Prevent lookahead and speculative execution from advancing state.
- [ ] G10 Audit OPEN, FETCH, FETCHOBS, GETVAR, ATTR, CLOSE and file handles across replacement, spill and nested calls.
- [ ] G11 Verify macro timing, quoting, scope, return codes, CALL EXECUTE and generated source against a multi-step program.
- [ ] G12 Bound regular-expression handle lifetimes and compiled-pattern reuse. Test stale IDs, replacements and cleanup.
- [ ] G13 Separate host-dependent calls, file access and session effects from pure evaluation. Prove exactly-once execution and a clear denial path.
- [ ] G14 Inventory FCMP, DS2, package, method and IML calling conventions separately. Add capability checks for unsupported runtimes.

## 8. Connect procedures to the shared engine

Start a group only once its input, calculation and output contracts have independent checks. Keep parsing and rendering with each procedure. For each item require at least one actual SAS program through the CLI, a traced strict run on spilled WORK, matched results and metadata, a failure test and a reference to the exact options covered.

- [ ] H01 Expand SUMMARY and MEANS to formatted and multiple CLASS effects, BY groups, weighted statistics and additional output shapes.
- [ ] H02 Route FREQ and TABLES through sparse counting and contingency tests. Compare list, cross-tab and OUT= results.
- [ ] H03 Route CORR and covariance output through shared pairwise state. Test pairwise deletion and NOMISS.
- [ ] H04 Route RANK and UNIVARIATE through sorted statistics. Check percentiles, ties and original observation order.
- [ ] H05 Route REG through shared least squares, selection and diagnostics. Compare OUTEST, OUTPUT, influence, aliases and missing rows.
- [ ] H06 Route GLM and ANOVA through shared design and effect tests. Check requested SS types, contrasts, LSMEANS, PDIFF and limits.
- [ ] H07 Route LOGISTIC through shared fitting and scoring. Check event orientation, binomial trials, CLASS coding and odds ratios.
- [ ] H08 Route GENMOD through shared GLM likelihood and covariance. Check offsets, scale, residuals and link-scale contrasts.
- [ ] H09 Route GLMSELECT and HPGENSELECT through verified selection policies. Compare the full path and final refit.
- [ ] H10 Connect STORE, RESTORE and scoring to versioned OpenSAS models. Test across processes and diagnose incompatible formats.
- [ ] H11 Connect TTEST, nonparametric procedures and distribution tests to reusable grouping, rank and tail calculations.
- [ ] H12 Connect MIXED, GLIMMIX and repeated-measures consumers after subject and covariance checks.
- [ ] H13 Connect LIFETEST, PHREG and related survival procedures after risk-set and tie checks.
- [ ] H14 Connect survey procedures after design-based variance checks. Compare strata and replicate diagnostics.
- [ ] H15 Connect PCA, factor analysis, discriminant analysis and other multivariate consumers after matrix checks.
- [ ] H16 Connect forecasting, time-series and econometric procedures after ordered-series checks.
- [ ] H17 Connect clustering, spatial and other pairwise procedures after tiled-operator checks.
- [ ] H18 Connect Bayesian and simulation consumers after verifiable random streams and diagnostic storage.

## 9. Outputs, coverage and release checks

- [ ] J01 Stream PRINT and other row listings with pagination, titles, footnotes and bounded line buffering.
- [ ] J02 Share REPORT and TABULATE grouping, ordering, breaks and computed columns. Check multi-level totals and display formats.
- [ ] J03 Add typed streaming ODS objects. Verify object names, paths, selection, exclusion, output data and empty results.
- [ ] J04 Budget graphics and document rendering. Verify multi-page output, font fallback and cleanup on writer failure.
- [ ] J05 Match library and metadata behavior for CONTENTS, DATASETS, COPY, APPEND and comparisons, including open handles and failed updates.
- [ ] J06 Classify every remaining Base and SAS/STAT inventory entry by actual dispatch, ordinary support, engine coverage and missing evidence.
- [ ] J07 Keep platform, archived, CAS, Viya and licensed-product decisions separate. Verify the correct release and product before advertising support.
- [ ] J08 Resolve missing guide evidence for AGGREGATION, COMPILE, HPEXPORT, HPRISK, RDC, RDPOOL, RDSEC, RISK and MDDB.
- [ ] J09 Check each online-only callable entry and reconcile grouped dictionary headings, aliases, CALL forms and overloads.
- [ ] J10 Add automated failure reduction and saved seeds for generated DATA, SQL, missing-cell and numerical test cases.
- [ ] J11 Add statistical performance baselines alongside the SQL workloads. Track time, process memory and bytes written at fixed model width.
- [ ] J12 Audit all acceptance scenarios against current tests. Record release, exact syntax, source, expected result and bounded evidence separately.
- [ ] J13 Recheck upstream compatibility changes before each proposed checkpoint. Keep specific issue regressions in the same test suites.
- [ ] J14 Review the full diff for unrelated data, credentials, output files and accidental fixture edits. Obtain explicit approval before publishing anything.
