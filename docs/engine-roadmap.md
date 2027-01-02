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

### Resource checkpoint

- C01 covers [admission and replay](shared-execution.md#input-admission-and-replay) for the five batch sources and one-pass text input. Refused programs left both records in a pipe and preserved the original WORK table. ZIP remains an unsupported device until D13.
- C02 follows [SAS 9.4 M9 cursor behavior](engine-testing.md#input-admission-and-cursor-lifetime). DATA handles expire at RUN. Macro handles survive steps and can block a DATA replacement. Tests of internal catalog eviction cover pinned old readers. Locking across all PROCs and permanent libraries remains open.
- C03 separates [operator memory, process RSS, retained descriptors, temporary traffic and peak WORK space](engine-testing.md#session-resource-measurements). The strict 262,144-row DATA, SORT and SUMMARY check used a 2 MiB budget and ended with zero live WORK bytes. Retained metadata measures logical table descriptors at step boundaries.
- The gate passed 3,670 unit tests, 12 programs and 3,837 main corpus cases. All 1,126 supplemental cases passed. Seeds 94 and 3306 each matched 30 statistical references. Seed 94 matched 130 SQL and 36 generated INFILE cases. The paired Debug comparison against B20 found no confirmed regression across 29 SQL workloads.
- C04 checks [bounded CLI output](engine-testing.md#cli-output-checks). A million records matched the prior CLI byte for byte on FILE PRINT, PUT, a SQL listing and a single DO loop. At one million rows each process peaked at the same RSS as at 8,192 rows. Closing the output pipe after 16 KiB left no new DATA file. Merged streams preserve output order using temporary storage.
- The C04 gate passed 3,672 unit tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. Seeds 94 and 3306 matched 30 statistical cases each. Seed 94 matched 130 SQL queries and 36 generated INFILE cases. Paired Debug runs against C03 found no confirmed regression across 29 workloads. The web demo returned exact listing and log bytes on three successive programs.
- C05 adds [storage fault tests](engine-testing.md#storage-fault-tests). A failed WORK flush prevents publication. A short page read cannot skip a row. The native writer now waits for companion files before committing the data. Fifteen injected directory failures preserved the old rows, CSV and labels in the test directory. See [limits on recovery](shared-execution.md#storage-failure-handling).
- The C05 gate passed 3,675 tests, 12 programs and 3,837 main corpus cases. All 1,126 supplemental cases passed. Seeds 94 and 3306 each matched 30 statistical references. Seed 94 matched 130 SQL queries and 36 generated INFILE cases. Paired Debug runs against C04 found no confirmed regression across 29 workloads.
- C06 extends [staged replacement](shared-execution.md#replacing-a-permanent-table) to eligible plain directory outputs for DATA, SQL, MEANS and SUMMARY alongside SORT. Two internal readers kept their positions through a failed rename and a retry. With 16 and 4,096 observations the in-place DATA step used the same 53,504 operator bytes under a 128 KiB limit.
- [SAS OnDemand 9.4 M9](engine-testing.md#live-sas-comparison-for-open-permanent-members) refused all five writers until the last macro OPEN closed, even through a second libref. OpenSAS matches the tested errors, cursor positions and unlocked results. C10 resolved the VARFMT capitalization difference.
- The C06 gate passed 3,676 tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. WebAssembly compiled. Seeds 94 and 3306 matched 30 statistical cases each. Seed 94 matched 130 SQL queries and 36 generated INFILE cases. The paired Debug run found no confirmed regression against C05 across 29 workloads.
- C07 adds [cooperative cancellation](shared-execution.md#query-cancellation). An interrupt before publication stops the submission and releases private WORK, sort runs, SQL indexes and model files. A blocked read may need to return first. Results already published stay in place.
- [SAS OnDemand 9.4 M9](engine-testing.md#live-sas-cancellation-comparison) preserved the original two rows after a live interruption. The [CLI checks](engine-testing.md#cancellation-and-recovery) also matched RUN CANCEL in DATA, SORT, SUMMARY, MEANS and SQL. At 4,096 rows and MEMSIZE=128K, tracked temporary space fell from a peak of 453,656 bytes to zero.
- The C07 gate passed 3,679 tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. WebAssembly matched the native RUN CANCEL output and log. Seeds 94 and 3307 each matched 30 statistical references. Seed 94 matched 130 SQL queries and 36 generated INFILE cases. Paired Debug runs against C06 found no confirmed regression across 29 workloads.
- C08 adds [wide row and schema checks](shared-execution.md#wide-rows-and-schemas). A scan can take a single wide row and a disk-backed sort can pack its runs when column blocks exceed the workspace. The current native writer supports at most 4,094 columns in one attributes subheader. Page size and text metadata can reduce this limit.
- [SAS OnDemand 9.4 M9](engine-testing.md#live-sas-width-comparison) and OpenSAS preserved the final byte of a 32,767-byte field and the numeric ID after it. Both accepted the 257-column example and rejected a 32,768-byte character declaration. The diagnostics differ.
- In the [64 KiB INFILE tests](engine-testing.md#wide-row-and-schema-checks), the first rejected shapes were 15,838 character bytes and 111 fields of 128 bytes, each with an additional numeric ID. The pipe remained unread and the previous WORK member survived. A separate failure on the second observation also preserved the prior table. Six rows forced a disk merge with all 257 columns at 1 MiB.
- The C08 gate passed 3,686 tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. WebAssembly matched the native output and log for the valid fixture. Seeds 94 and 3308 each matched 30 statistical references. Seed 94 matched 130 SQL queries and 36 generated INFILE cases. Paired Debug runs against C07 found no confirmed regression across 29 workloads.
- C09 [reuses completed projections and sorted indexes](shared-execution.md#reusing-projected-inputs) within a statement. Each reader has its own cursor and disk buffer. Reuse excludes filtered, computed, grouped and parameterized projection results. Right-side indexes can still serve independent join predicates over the same raw columns.
- [Four mixed SQL queries](engine-testing.md#temporary-io-and-replay-counts) at 256 KiB reduced temporary writes from 1,410,400 to 918,400 bytes and reads from 3,068,000 to 1,137,368. Three pipe-to-WORK jobs needed six full passes instead of ten. The partitioned running sum read 3,291,360 bytes instead of 7,355,040 at 2,050 rows. These are workload-specific counters.
- [SAS OnDemand 9.4 M9](engine-testing.md#live-sas-reuse-comparison) matched all 31 output lines at both OpenSAS budgets. Seed 3309 matched SQLite in 60 additional column-order checks. Replacing the source between statements produced fresh rows. Interrupting a spilled chained join preserved the original output.
- The C09 gate passed 3,687 tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. WebAssembly matched the native log and output. Seeds 94 and 3309 each matched 30 statistical references. Seed 94 matched 130 SQL queries and 36 generated INFILE cases. Paired Debug runs against C08 found no confirmed regression across 29 workloads.
- C10 [preserves metadata through WORK and native files](shared-execution.md#metadata-round-trips). SAS OnDemand 9.4 M9 opened the OpenSAS native file and returned all four rows, the labels, formats, informats, byte widths, UTF-8 and signed sort ranks. SQL retained renamed keys. A DATA step copy cleared the sort order and table label.
- [Metadata checks](engine-testing.md#metadata-round-trips) include 640 rows through a 17,920-byte WORK file, 130 sort keys and generated DROP and RENAME combinations. Native sort decoding covers x64. Encoding tags do not convert character data. V5 transport retains the labels and physical field widths and reports no sort order or encoding tag.
- The C10 gate passed 3,689 tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. Seeds 94 and 3310 each checked 36 generated sort projections and 30 statistical references. Seed 94 matched 130 SQL queries and 36 INFILE cases. The paired Debug comparison found no confirmed regression against C09 across 29 workloads.
- C11 handles [observation limits and ODS settings](shared-execution.md#observation-limits-and-ods) on eligible DATA, SORT, NWAY SUMMARY or MEANS and single-input SQL plans. The previous streamed SORT returned nine rows instead of three. Ordinary SQL ignored global limits on a plain source. Both now match the [SAS 9.4 M9 checks](engine-testing.md#session-settings).
- At 128 and 512 KiB, the same 1,100 rows exercised disk and memory WORK. OBS=0 read no batches. Twelve strict refusals left permanent files untouched. A pipe retained both records. Limited joins, subqueries, set operations and ODS trace still need ordinary execution.
- The C11 gate passed 3,691 tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. WebAssembly matched the native log and output. Seeds 94 and 3311 each checked 24 generated row ranges and 30 statistical references. Seed 94 matched 130 SQL queries, 36 generated INFILE cases and eight grouped comparisons. Paired Debug runs found no confirmed regression against C10 across 29 workloads.
- The [Summary follow-up](engine-testing.md#summary-capture) covers the first part of J03. [MEANS and SUMMARY PRINT](shared-execution.md#saving-a-summary-table) can print and save grouped results with BY, CLASS, WEIGHT, FREQ and fixed percentiles. The 128 KiB test printed 1,100 groups and saved them to disk WORK. All 15 weighted reference rows matched SAS 9.4 M9. J03 remains open for additional objects and bounded paths.
- C12 verifies [parallel run sorting](shared-execution.md#parallel-run-sorting) for native packed PROC SORT with explicit THREADS. At 896 KiB the [two-thread checks](engine-testing.md#parallel-sort-checks) preserved all 16,387 ordinals and 22 first observations with the same disk traffic as serial sorting. Eight uneven runs exercised three merge passes and cancellation. Defaults remain serial. SAS OnDemand 9.4 M9 matched all 56 IDs from the [SAS fixture](../tests/fixtures/stream_parallel_sort.sas).
- D01 streams [concatenated SET inputs](shared-execution.md#concatenated-set) in source order. All 34 [SAS 9.4 M9 log lines](engine-testing.md#concatenated-set-checks) matched in ordinary execution and strict runs with WORK and native files. The shared executor now handles a repeated IN= name. D08 tracks interleaved SET with BY, which still uses ordinary execution.
- The D01 gate passed 3,699 tests, 12 programs, 3,837 main and 1,126 supplemental cases. WebAssembly matched the native fixture output and log. Seeds 94 and 3315 each matched 30 statistical references. Seed 94 matched 130 SQL queries and 36 generated INFILE cases. Paired Debug runs against C12 found no confirmed regressions across 29 SQL workloads.
- D02 supports [ordered match-merge](shared-execution.md#ordered-match-merge). Two left and three right rows with the same key produced three observations. The ordinary and bounded executors now preserve assignments to held columns and IN= flags. All 58 [SAS reference lines](engine-testing.md#ordered-match-merge-checks) matched in ordinary, bounded WORK and bounded native runs.
- [Positional MERGE](shared-execution.md#positional-merge) now streams without BY using the same readers. All 14 [additional SAS lines](engine-testing.md#positional-merge-checks) matched in all three modes. The disk WORK test paired 1,026 and 2,051 rows into 2,051 observations at a tracked peak of 53,504 bytes.
- The D02 follow-up passed 3,701 tests, 12 examples, 3,837 main and 1,126 supplemental cases. WebAssembly matched the native positional fixture. Statistical seeds 94 and 3317 matched 30 references each. Seed 94 matched 130 SQL queries and 36 generated INFILE cases. Paired Debug runs found no confirmed regressions across 29 SQL workloads against the build with ordered MERGE only.
- D03 adds [ordered UPDATE](shared-execution.md#ordered-update) on the shared MERGE cursors. The DATA program runs once per transaction, and automatic output waits for the last change to each observation. [SAS checks](engine-testing.md#ordered-update-checks) cover inserted keys, duplicate masters, explicit output, missing values and flags.
- The D03 gate passed 3,704 tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. The 128 KiB disk WORK run matched the 1 MiB memory run on 1,027 outputs. Statistical seeds 94 and 3318 matched 30 references each. WebAssembly matched the native UPDATE program. The engine suite passed 130 SQL queries and 36 generated INFILE cases. Paired checks found no confirmed regression in the UPDATE example or 29 SQL workloads.
- D04 adds [POINT= and KEY=](shared-execution.md#direct-set-access) on WORK and native inputs. All 111 [SAS 9.4 M9 lines](engine-testing.md#direct-set-checks) matched in three modes. The 128 KiB run spilled the key index and matched the 1 MiB run at a peak of 82,069 tracked bytes. OpenSAS stores index definitions and builds a lookup when first needed in each step. External SAS index files and MODIFY KEY= remain unsupported.
- The D04 gate passed 3,705 tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. WebAssembly matched the native log and output. Seeds 94 and 3319 matched 30 statistical references each. Seed 94 passed 130 SQL queries and 36 generated INFILE cases. Paired Debug runs against D03 found no confirmed regression across 29 SQL workloads, UPDATE and reverse POINT= reads.
- D05 routes [conditional OUTPUT to multiple tables](shared-execution.md#multiple-data-outputs) in one DATA step. Independent filters and column lists share the input scan. The [SAS 9.4 M9 checks](engine-testing.md#multiple-data-output-checks) matched 69 log lines in three modes. Both budgets returned 5,123 rows. At 128 KiB the larger WORK tables spilled, the smallest stayed resident and tracked operator allocations peaked at 86,140 bytes.
- The D05 gate passed 3,706 tests, 12 programs, 3,837 main and 1,126 supplemental cases. WebAssembly matched the CLI. Seeds 94 and 3320 each matched 30 statistical references. Seed 94 passed 130 SQL queries and 36 INFILE cases. Paired Debug checks against D04 found no confirmed regression across 29 SQL workloads, UPDATE, POINT= or conditional OUTPUT.
- D06 adds [arrays, subscripts and loops](shared-execution.md#data-arrays-and-loops) to the ordered DATA executor. All 48 [SAS 9.4 M9 lines](engine-testing.md#data-array-checks) and three warnings matched in three modes. The tracked peak went from 113,214 bytes for 65 rows to 113,234 bytes for 2,049 rows at 128 KiB. Tables can spill while live array elements must fit the step budget.
- The D06 gate passed 3,708 tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. WebAssembly matched the CLI. Seeds 94 and 3321 each matched 30 statistical references. Seed 94 passed 130 SQL queries and 36 generated INFILE cases. Paired Debug checks against D05 found no confirmed regression in 29 SQL workloads or four DATA cases.
- D07 streams [held INPUT records and record pointers](shared-execution.md#external-text-files). All 76 [SAS 9.4 M9 markers](engine-testing.md#held-input-and-record-pointer-checks) matched in ordinary and strict 256 KiB runs. `@`, `@@`, `/` and `#n` survive 16 KiB refills. Independent INPUT statements remain D08.
- When a held INPUT stops advancing, both execution modes check whether a STOP condition ran and still has a future stopping point. All four direct STOP comparisons from SAS 9.4 M9 returned four rows. Skipped checks after DELETE, RETURN or a subsetting IF now fail promptly on a stalled read. Seed 94 checked 185 generated rows per configuration (555 across three configurations).
- The D07 gate passed 3,710 tests, 12 programs, 3,837 main cases and 1,126 supplemental cases. WebAssembly matched the CLI. Seeds 94 and 3322 each matched 30 statistical references. Seed 94 passed 130 SQL queries, 36 generated INFILE cases and the record-pointer checks. Paired Debug checks against the pre-fix D07 build found no confirmed regression in 29 SQL workloads or five DATA cases.
- Next, D08 covers independent and conditional INPUT statements, interleaved SET with BY and mixed SET, MERGE or INFILE reads.

## 3. Make resource and failure behavior predictable

- [x] C01 Audit plan admission for every input kind. Reject unsupported work before consuming a one-shot source or publishing output.
- [x] C02 Test descriptor lifetimes with two cursors, EOF, CLOSE, rewind, overwrite and eviction while another reader remains active.
- [x] C03 Record peak operator bytes, process memory, retained metadata, temporary reads and writes and peak WORK space separately.
- [x] C04 Bound final listing and PUT buffering. Compare exact bytes and memory on a million-row output and a failed destination.
- [x] C05 Exercise disk-full, interrupted output and short reads through fault injection. Verify that existing tables and sidecars survive.
- [x] C06 Extend staged replacement to existing permanent destinations. Verify two readers, replacement failure and consistent metadata.
- [x] C07 Define query cancellation and recoverable cleanup across WORK, temporary sort runs, SQL indexes and model files.
- [x] C08 Bound large character values and very wide schemas. Test the exact first row or column that exceeds a budget.
- [x] C09 Reduce repeated spooling by reusing stable projected inputs. Compare total bytes written and replay counts on mixed workloads.
- [x] C10 Preserve sort metadata, label, format, length and encoding across native, WORK and transport round trips.
- [x] C11 Check strict execution with active OBS, FIRSTOBS and ODS settings. Emit a precise reason whenever a plan is declined.
- [x] C12 Validate parallel execution budgets and stable tie ordering before enabling concurrent operators by default.

## 4. Extend DATA steps and external inputs

- [x] D01 Add concatenated SET sources with different widths, IN=, END= and NOBS=. Check source order and PDV carryover.
- [x] D02 Stream ordered match-merge and positional MERGE. Two left and three right rows for one key produce three observations. Without BY, pair by position until the longest input ends.
- [x] D03 Stream ordered UPDATE, including unmatched insertions, repeated transactions, automatic and explicit output, and missing-value replacement rules.
- [x] D04 Stream SET POINT= and KEY=. Check duplicate keys, reverse and repeated reads, misses, EOF and error status.
- [x] D05 Support multiple named OUTPUT targets and conditional writes. Preserve independent descriptors and stage each result.
- [x] D06 Support arrays, subscripts and loops in the bounded DATA plan. Checked temporary and retained values across batches. Live arrays must fit the step budget.
- [x] D07 Implement held input records and explicit record pointers. Compare @, @@, / and # across refills.
- [ ] D08 Handle multiple INPUT statements, conditional reads, interleaved SET with BY and mixed SET, MERGE or INFILE reads. Check input lifetimes, source options and EOF without a partial output row.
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
