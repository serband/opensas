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

## Query coverage

The pattern comes from [DuckDB query verification](https://duckdb.org/docs/2.0/dev/sqllogictest/intro#query-verification). Each small query runs on the shared engine with 8 MiB and 256 KiB. Compatible cases also run in the ordinary interpreter. The checker requires the requested plan, checks SQLRC and SQLOBS, decodes the output file, and compares column types, row counts, values and order against SQLite. All projected columns participate in tie breaking where needed. The checker handles both mixed metadata/data pages and separate data pages.

The [generator](../scripts/engine_queries.py) composes projections, DISTINCT, zero to three joins, compound predicates, grouping by expressions or positions, hidden aggregates in HAVING, CALCULATED aliases and mixed sort directions. The seed also varies input cardinality, skew and missing-value frequency. Generated statements include correlated EXISTS with distinct counts and a remerge that selects all tied maxima. The default includes 32 generated statements and 36 fixed cases at the seed-selected size, plus 58 fixed combinations and four generated range queries on 101 rows. The small input keeps the cost of the ordinary interpreter’s repeated scans manageable.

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
