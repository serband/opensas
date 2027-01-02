"""Verify PROC SQL and compare fixed workloads with a pinned or paired baseline."""
import argparse
from dataclasses import replace
import hashlib
import json
import os
from pathlib import Path
import platform
import random
import shutil
import sqlite3
import subprocess
from statistics import median, stdev, variance
import sys
import tempfile
from time import perf_counter

import check_cancel
import check_delivery
import check_group_query
import check_infile
import check_replacement
import check_resources
import check_merge
import check_update
import check_direct
import check_arrays
import check_records
import check_outputs
import check_metadata
import check_ods
import check_ods_report
import check_concat
import check_parallel_sort
import check_settings
import check_reuse
import check_wide
from engine_queries import (Case, Remerge, COMPLEX, COMPLEX_PERF, ENGINE_ONLY, FIXED, NESTED,
                            NESTED_PERF, RANGE_CASES, RANGE_PERF, SCALE, generated, generated_range, setup)
from engine_verify import dataset, reference, verify

# Timings include starting the CLI and writing the result. Generation, the
# reference engine and reading/verifying output are outside the timed region.
PERF_ROWS = 8193
PERF_SEED = 94
BUDGETS = (0, 8192, 256)
# Relative change and minimum absolute increase, both required.
LIMITS = {"ms": (0.30, 10), "rss_kib": (0.25, 4096),
          "peak": (0.20, 16384), "spill": (0.25, 65536)}


def correctness(exe, seed, cases, only):
    rows = (257, 511, 1023, 1024, 1025)[seed % 5]
    indexes = range(cases) if only is None else [only]
    suite = list(FIXED + NESTED) if only is None else []
    suite.extend(generated(seed, i) for i in indexes)
    print(f"seed={seed} rows={rows} generated={len(indexes)} fixed={len(suite)-len(indexes)}", flush=True)
    observations = 0
    with dataset(exe, rows, seed) as (folder, db):
        for case in suite:
            try:
                answer = reference(db, case)
                for kib in BUDGETS:
                    verify(folder, exe, case, kib, answer)
                observations += len(answer[1])
            except Exception:
                print(f"Failed {case.name}, seed={seed}, rows={rows}\n{case.sql}", file=sys.stderr)
                if case.name.startswith("seed-"):
                    print(f"Replay with --seed {seed} --only {case.name.split('-')[-1]}", file=sys.stderr)
                raise
    print(f"{len(suite)} queries matched {observations} reference rows at each of {BUDGETS}")


def check_complex(exe, seed):
    # Keep the ordinary correlated reference small. The independent scale
    # and timing checks below exercise the indexed shared path separately.
    count = 0
    with dataset(exe, 101, seed) as (folder, db):
        random_ranges = tuple(generated_range(seed, i) for i in range(4))
        for case in COMPLEX + ENGINE_ONLY + RANGE_CASES + random_ranges:
            if case.name == "mixed_full" and sqlite3.sqlite_version_info < (3, 39):
                continue
            answer = reference(db, case)
            for kib in (BUDGETS[1:] if case in ENGINE_ONLY or case in RANGE_CASES else BUDGETS):
                verify(folder, exe, case, kib, answer)
            count += 1
    print(f"{count} compound, correlated and expression queries matched")


def check_calculated(exe, seed):
    """Compare SAS-only clauses with independent SQL or Python equivalents."""
    rng = random.Random(f"{seed}/calculated")
    factor = rng.choice([2, 3, 7])
    offset = rng.randint(1, 5)
    divisor = rng.choice([3, 5, 7])
    expr = f"qty*{factor}+{offset}"
    cases = [
        (Case("case_alias", f"""select id,{expr} as f,
            case when calculated f>15 then 1 else 0 end as g from o.lines order by id"""),
         f"select id,{expr},case when {expr}>15 then 1 else 0 end from o.lines order by id"),
        (Case("row_having", f"""select id,{expr} as qty from o.lines
            where flag=1 having calculated qty>15 and qty<11 order by id"""),
         f"select id,{expr} from o.lines where flag=1 and {expr}>15 and qty<11 order by id"),
        (Case("rename", "select id,qty as f from o.lines where f=3 order by id"),
         "select id,qty from o.lines where qty=3 order by id"),
        (Case("order_case", f"""select id,{expr} as f from o.lines
            order by case when calculated f>15 then 0 else 1 end,id"""),
         f"select id,{expr} from o.lines order by case when {expr}>15 then 0 else 1 end,id"),
        (Case("summary_shadow", """select k,sum(qty) as qty,calculated qty+1 as g
            from o.lines group by k order by k"""),
         "select k,sum(qty),sum(qty)+1 from o.lines group by k order by k"),
    ]
    for term in ["calculated f+0", f"mod(2*calculated f,{divisor})"]:
        expected = term.replace("calculated f", f"({expr})")
        case = Remerge("compound_key", f"""select {expr} as f,count(*) as n
            from o.lines group by {term} order by f""",
            reference_sql=f"select {expr} as f,count(*) over(partition by {expected}) from o.lines order by f")
        cases.append((case, case.reference_sql))
    chained = Remerge("chained_key", f"""select id,{expr} as f,calculated f*2 as g,count(*) as n
        from o.lines group by mod(calculated g,{divisor}) order by id""",
        reference_sql=f"""select id,{expr},({expr})*2,
            count(*) over(partition by mod(({expr})*2,{divisor})) from o.lines order by id""")
    cases.append((chained, chained.reference_sql))
    cases.append((Case("calculated_exists", """select id,qty+0 as f from o.lines
        where calculated f=3 and exists (select cid from o.buyers where cid=1) order by id"""),
        "select id,qty from o.lines where qty=3 order by id"))
    with dataset(exe, 1025, seed) as (folder, db):
        for case, oracle in cases:
            answer = reference(db, Case(case.name, oracle))
            for kib in BUDGETS:
                verify(folder, exe, case, kib, answer)

        # Include empty, entirely missing and singleton samples. A second
        # argument plus COUNT(*) forces the compact result spool and replay.
        stats = """n(distinct amt) as a,freq(unique amt) as b,std(distinct amt) as s,
                   var(distinct amt) as v,stderr(distinct amt) as e,css(distinct amt) as c,
                   cv(distinct amt) as cvx,t(distinct amt) as tx"""
        for predicate in ["", " where amt is null", " where id=1", " where id<0"]:
            values = [x for x, in db.execute("select distinct amt from o.lines" + predicate) if x is not None]
            n = len(values)
            sd = stdev(values) if n > 1 else None
            var = variance(values) if n > 1 else None
            se = sd / n**0.5 if n > 1 else None
            mean = sum(values) / n if n else None
            css = sum((x - mean)**2 for x in values) if n else None
            expected = (n, n, sd, var, se, css, 100 * sd / mean if sd and mean else None,
                        mean / se if se else None)
            for replay in (False, True):
                extra = ",count(*) as total,count(distinct tag) as tags" if replay else ""
                case = Case("distinct_moments", f"select {stats}{extra} from o.lines{predicate}")
                counts = db.execute("select count(*),count(distinct tag) from o.lines" + predicate).fetchone() if replay else ()
                row = expected + counts
                for kib in BUDGETS:
                    verify(folder, exe, case, kib, (len(row), [row]), tolerance=1e-11)

        job = folder / "forward.sas"
        for sql, message in [
            *((f"select {query}", "is not a CALCULATED column") for query in (
                "qty as f,calculated f+1 as g from o.lines",
                "qty as f from o.lines where calculated f=3",
                "qty as f from o.lines having calculated f=3",
                "qty as f,count(*) as n from o.lines group by calculated f",
                "qty as f from o.lines order by calculated f",
                "qty,calculated qty+1 as g from o.lines",
            )),
            ("select id,calculated f+1 as g,qty*2 as f from o.lines", "CALCULATED column f is not yet defined"),
            ("select qty as f,count(*) as n from o.lines group by calculated bad+1",
             "Cannot resolve CALCULATED column in GROUP BY"),
        ]:
            for kib in (0, 256):
                job.write_text(f"libname o '.'; options memsize={kib}k; proc sql; {sql}; quit;\n")
                result = subprocess.run([exe, "--work-dir", ".", job.name], cwd=folder,
                                        capture_output=True, text=True, timeout=30)
                if result.returncode != 1 or message not in result.stderr or result.stdout:
                    raise ValueError(f"invalid CALCULATED reference in {sql}: {result.stderr[:500]}")
    with dataset(exe, 8193, seed) as (folder, db):
        grouped = Case("distinct_replay", """select flag,count(*) as rows_in,avg(distinct amt) as m,
            std(distinct amt) as s,var(unique amt) as v,n(distinct tag) as tags
            from o.lines group by flag order by flag""")
        answer = []
        for key, count, tags in db.execute("select flag,count(*),count(distinct tag) from o.lines group by flag order by flag"):
            values = [x for x, in db.execute(
                "select distinct amt from o.lines where flag=? and amt is not null", (key,))]
            answer.append((key, count, sum(values)/len(values), stdev(values), variance(values), tags))
        for kib in BUDGETS:
            metrics = verify(folder, exe, grouped, kib, (6, answer), tolerance=1e-11)
            if kib == 256 and not metrics["distinct_write"]:
                raise ValueError("expected the distinct moments sort to spill")

    print("Calculated aliases and distinct moments matched at all budgets")


def check_call_order(exe):
    # Force a physical batch boundary. WHERE skips every third input,
    # and the conditional LAG2 advances only on the remaining odd IDs.
    for n in (1023, 1024, 1025):
        expected = ["ID", "PREV", "PREV2", "DELTA"]
        prev, odds = None, []
        for ident in range(1, n + 1):
            if ident % 3 == 0:
                continue
            prev2 = None
            if ident % 2:
                prev2 = odds[-2] if len(odds) == 2 else None
                odds = [*odds[-1:], ident]
            delta = None if prev is None else ident - prev
            expected.extend("." if v is None else str(v) for v in (ident, prev, prev2, delta))
            prev = ident
        for kib in BUDGETS[1:]:
            with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
                job = Path(tmp) / "order.sas"
                job.write_text(f"""data have; do ID=1 to {n}; output; end; run;
options memsize={kib}k;
data want;
  set have;
  where mod(ID,3) ne 0;
  PREV=lag(ID);
  if mod(ID,2)=1 then PREV2=lag2(ID);
  DELTA=dif(ID);
run;
options memsize=max;
proc print data=want noobs; run;
""")
                result = subprocess.run([exe, "--work-dir", ".", job.name], cwd=tmp,
                                        env=dict(os.environ, OPENSAS_PLAN="1", OPENSAS_REQUIRE_ENGINE="1"),
                                        capture_output=True, text=True, timeout=30)
            plans = [line for line in result.stderr.splitlines() if line.startswith("OPENSAS_PLAN ")]
            selected = n - n // 3
            stats = f"rows={n} selected={selected} batches={(n + 1023) // 1024} output={selected} limit={kib * 1024} "
            if (result.returncode or result.stdout.split() != expected or len(plans) != 1
                    or "op=data eval=ordered" not in plans[0] or stats not in plans[0]):
                raise ValueError(f"DATA queue mismatch at {n} rows, {kib} KiB\n{result.stderr[:1000]}")
    print("Ordered DATA queues matched across 1023/1024/1025 rows at both budgets")


def check_failed_replacement(exe):
    # Two numeric columns overflow the staging buffer well before the
    # last input breaks BY order. Neither a retry nor a prefix is safe.
    program = """options nosyntaxcheck;
data src;
  do i=1 to 5000;
    x=i;
    if i=5000 then x=0;
    output;
  end;
run;
data dest; x=17; run;
options memsize=256k;
data dest; set src; by x; if i=1 then put 'MARKER'; run;
options memsize=max;
data _null_; set dest; put x=; run;
"""
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        job = Path(tmp) / "failure.sas"
        job.write_text(program)
        result = subprocess.run([exe, "--work-dir", ".", job.name], cwd=tmp,
                                env=dict(os.environ, OPENSAS_PLAN="1", OPENSAS_REQUIRE_ENGINE="1"),
                                capture_output=True, text=True, timeout=30)
    lines = result.stderr.splitlines()
    if (result.returncode != 1 or lines.count("MARKER") != 1
            or [line for line in lines if line.startswith("x=")] != ["x=17"]
            or result.stderr.count("BY variables are not properly sorted") != 1
            or "fallback=" in result.stderr):
        raise ValueError(f"Failed WORK replacement replayed or changed output\n{result.stderr[:1000]}")


def check_listing(exe):
    # Force a spill for both the intermediate WORK table and the listing.
    # The last SELECT checks that the earlier outputs remain readable.
    with dataset(exe, 4097, PERF_SEED) as (folder, _):
        program = """libname o '.';
title 'Range checks';
proc sql;
  create table a as select id,tag,qty from o.lines;
  create table b as select id,tag,qty from a group by id;
  select id label='Key',tag,qty from b order by id desc;
  select id from b where id<0;
  select count(*) as total from a;
quit;
%put OBS &sqlobs &sqlrc;
"""
        def run(options):
            (folder / "listing.sas").write_text(options + program)
            return subprocess.run([exe, "--work-dir", ".", "listing.sas"], cwd=folder,
                                  env=dict(os.environ, OPENSAS_PLAN="1"), timeout=30,
                                  check=True, capture_output=True, text=True)
        ordinary = run("")
        shared = run("options memsize=256k;\n")
        log = shared.stderr
        if (ordinary.stdout != shared.stdout or "4097" not in shared.stdout or
                log.count("sink=listing") != 3 or log.count("sink=work") != 2 or
                "No rows were selected" not in log or "OBS 1 0" not in log or
                "fallback=" in log or "materialized" in log):
            raise ValueError(f"listing or statement chain mismatch\n{log[:1600]}")
        print("SQL statement chain and disk-backed listing matched")


def check_nested(exe):
    with dataset(exe, 30000, PERF_SEED) as (folder, db):
        db.execute("create index o.line_key on lines(id)")
        db.execute("create index o.order_key on orders(oid)")
        # Hold the input and index size fixed and vary just the number
        # of times the prepared child executes. A new evaluator cache
        # per call used to leak ~14 MiB outside the engine budget.
        lookup = next(c for c in COMPLEX_PERF if c.name == "range_count")
        small = replace(lookup, sql=lookup.sql.replace("order by 1", "where l.id<=4096 order by 1"))
        control = verify(folder, exe, small, 256, reference(db, small))
        if control["calls"] != 4096:
            raise ValueError("unexpected parameter count in memory control")
        print("range_control", control)
        for case in SCALE + tuple(c for c in COMPLEX_PERF if c.name in ("range_count", "set_groups")):
            result = verify(folder, exe, case, 256, reference(db, case))
            if not result["spill"] or not result["rows"]:
                raise ValueError(f"{case.name} missed disk spill or returned no rows")
            print(case.name, result)
            if case == lookup:
                if result["indexed"] != 1 or result["calls"] != 30000:
                    raise ValueError("missing indexed correlation at scale")
                if result["rss_kib"] > control["rss_kib"] + 8192:
                    raise ValueError("correlated child memory grew by over 8 MiB")
        for case in RANGE_PERF:
            result = verify(folder, exe, case, 256, reference(db, case))
            check_range(case, result, 30000)
            if not result["nested_write"]:
                raise ValueError(f"{case.name} missed the disk-backed range index")
            print(case.name, result)
        # The correlated query emits some rows before hitting a duplicate.
        # Neither a scalar error nor a failed child spill may publish a table.
        original = set(folder.iterdir())
        for sql, work, message in (
            ("select (select id from o.lines) as v from o.orders", ".", "more than one row"),
            ("select l.id,(select e.seq from o.edges e where e.oid=l.oid) as v from o.lines l",
             ".", "more than one row"),
            ("select l.id,(select e.seq from o.edges e where e.oid=l.oid and e.seq>l.status) as v from o.lines l",
             ".", "more than one row"),
            ("select id from o.lines union select oid from o.orders", "nonexistent", "SpillIoError"),
            ("select id from (select id,tag from o.lines) t", "nonexistent", "SpillIoError"),
        ):
            program = f"options memsize=256k; proc sql;create table o.failed as {sql};quit;"
            log, _, _ = check_group_query.run(folder, exe, program, expected=1, work=work)
            if (message not in log or "fallback" in log or
                    set(folder.iterdir()) - original - {folder / "log", folder / "job.sas"}):
                raise ValueError(f"unexpected failure or partial output for {sql}\n{log[:500]}")
    print("Scalar cardinality and child spill failures left no partial tables")


def regressions(base, current):
    if base["rows"] != current["rows"]:
        raise ValueError("benchmark observation counts changed")
    return [key for key, (fraction, floor) in LIMITS.items()
            if current[key] - base[key] > max(floor, base[key] * fraction)]


def summarize(samples):
    out = {key: median(s[key] for s in samples) for key in LIMITS}
    if samples[0].get("resources"):
        out["resources"] = {k: median(s["resources"][k] for s in samples)
                            for k in samples[0]["resources"]}
    out.update(rows=samples[0]["rows"], group=samples[0]["group"],
               times=[s["ms"] for s in samples])
    return out


def check_range(case, result, rows):
    if result["ranges"] != 1 or result["calls"] != rows:
        raise ValueError(f"{case.name} missed the range index")
    if case.name != "greater_exists" and result["shortcuts"] != rows:
        raise ValueError(f"{case.name} scanned a range instead of using its summary")


def measure(folder, db, case, candidate, paired, runs):
    answer = reference(db, case)
    if (len(answer[1]) == 0) != (case.name == "key_holes"):
        raise ValueError(f"unexpected empty/nonempty reference for {case.name}")
    kib = 512 if case.name == "h2o_six" else 256
    samples = {"current": []}
    binaries = [("current", candidate)]
    if paired:
        binaries.append(("baseline", paired))
        samples["baseline"] = []
    # Warm each executable once. Alternate order on paired runs.
    for i in range(runs + 1):
        for name, exe in binaries:
            result = verify(folder, exe, case, kib, answer)
            if case.name in ("large_values", "h2o_six") and result["group"] != "sorted":
                raise ValueError(f"{case.name} missed external aggregation")
            if case.name == "tpch_q1" and (result["group"] != "hash" or result["spill"]):
                raise ValueError("small group set should fit in memory")
            if case.name in ("large_values", "h2o_six", "distinct_sort") and not result["spill"]:
                raise ValueError(f"{case.name} missed disk spill")
            required = {"distinct_counts": "distinct_write", "nested_in": "nested_write",
                        "scalar_lookup": "nested_write", "remerge": "remerge_write",
                        "joined_remerge": "remerge_write"}.get(case.name)
            if required and not result[required]:
                raise ValueError(f"{case.name} missed {required}")
            if case.name in ("range_count", "case_exists", "anti_having", "lookup_join"):
                if result["indexed"] != 1 or result["calls"] != PERF_ROWS:
                    raise ValueError(f"{case.name} missed the parameter index")
            if case in RANGE_PERF:
                check_range(case, result, PERF_ROWS)
            if i:
                samples[name].append(result)
        binaries.reverse()
    return {key: summarize(values) for key, values in samples.items()}


def identity(build, suite=FIXED):
    queries = repr((setup(PERF_ROWS, PERF_SEED), suite, PERF_ROWS, PERF_SEED))
    return dict(workload=hashlib.sha256(queries.encode()).hexdigest(), build=build,
                os=platform.system(), arch=platform.machine())


def load_baseline(path, expected, suite=FIXED):
    data = json.loads(path.read_text())
    if data["identity"] != expected or set(data["results"]) != {case.name for case in suite}:
        raise ValueError("incompatible baseline, check the build, workload and host")
    return data["results"]


def save(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as f:
        json.dump(data, f, indent=2, allow_nan=False)
        f.write("\n")
    os.replace(f.name, path)


def performance(args, suite=FIXED, prefix=""):
    root = Path("zig-out/engine-check")
    paired = args.reference
    if (prefix and args.reference_core_only) or (prefix == "complex-" and args.reference_nested_only):
        paired = None
    if prefix == "range-" and (args.reference_nested_only or args.reference_complex_only):
        paired = None
    path = args.baseline or root / f"{prefix}baseline-{args.build}.json"
    target = root / f"{prefix}last-run.json"
    if path.resolve() == target.resolve():
        raise ValueError("baseline and report must have different paths")
    key = identity(args.build, suite)
    previous = {}
    if not paired and not args.record and (args.baseline or path.exists()):
        previous = load_baseline(path, key, suite)
    report = dict(identity=key, results={}, failures=[], baseline=previous, retries={})
    with dataset(args.exe, PERF_ROWS, PERF_SEED) as (folder, db):
        if prefix == "complex-":
            db.execute("create index o.edge_key on edges(oid)")
            db.execute("create index o.order_key on orders(oid)")
        for case in suite:
            name = case.name
            for attempt in range(2):
                series = measure(folder, db, case, args.exe, paired, args.runs)
                current = series["current"]
                if paired:
                    previous[name] = series["baseline"]
                old = previous.get(name)
                failed = regressions(old, current) if old else []
                if not failed or attempt:
                    break
                # Confirm on fresh samples, requiring the same metric to fail twice.
                report["retries"][name] = dict(series, baseline=old, failed=failed)
            if attempt:
                failed = sorted(set(failed) & set(report["retries"][name]["failed"]))
            report["results"][name] = current
            delta = f" vs {old['ms']:.2f}" if old else ""
            print(f"{name:16} {current['ms']:8.2f}{delta} ms  peak={current['peak']} "
                  f"spill={current['spill']} rows={current['rows']}", flush=True)
            for metric in failed:
                report["failures"].append(f"{name} {metric} {old[metric]} -> {current[metric]}")
    save(target, report)
    if report["failures"]:
        raise SystemExit("Confirmed regressions\n" + "\n".join(report["failures"]))
    if not previous:
        save(path, dict(identity=key, results=report["results"]))
        print(f"Recorded baseline {path}. No earlier timings compared.")
    else:
        print(f"No confirmed regressions across {len(suite)} workloads. Report {target}")


def compare_data_timing(exe, reference_exe, runs, scan, setup, job, expected):
    """Require a correct result on each run and bounded execution on the candidate."""
    fraction, floor = LIMITS["ms"]
    required = {"multiple": "sink=multiple ", "arrays": "scan=native "}.get(scan, f"scan={scan} ")
    with tempfile.TemporaryDirectory(dir=".zig-cache") as temp:
        root = Path(temp)
        check_settings.run(root, exe, setup)
        for attempt in range(2):
            samples = [[], []]
            for i in range(runs + 1):
                for j in ((0, 1) if i % 2 == 0 else (1, 0)):
                    start = perf_counter()
                    _, _, log = check_settings.run(root, (reference_exe, exe)[j], job,
                                                   strict=bool(j), kib=128)
                    ms = (perf_counter() - start) * 1000
                    if ([s for s in log.splitlines() if s.startswith("SUM ")] != [expected]
                            or (j and required not in log)):
                        raise ValueError(log)
                    if i:
                        samples[j].append(ms)
            old, new = map(median, samples)
            print(f"{scan.upper()} {new:.2f} vs {old:.2f} ms over {runs} pairs after warmup, {expected}")
            if new - old <= max(floor, old * fraction):
                return
            if attempt:
                raise ValueError(f"Confirmed {scan.upper()} timing regression")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, default=Path("zig-out/bin/opensas"))
    parser.add_argument("--build", choices=["Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall"],
                        default="Debug")
    parser.add_argument("--seed", type=int, help="default is a fresh, printed seed")
    parser.add_argument("--cases", type=int, default=32)
    parser.add_argument("--only", type=int, help="replay one generated case by zero-based index")
    parser.add_argument("--runs", type=int, default=3, choices=[3, 5, 7, 9])
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--verify-only", action="store_true")
    mode.add_argument("--perf-only", action="store_true")
    parser.add_argument("--reference-core-only", action="store_true",
                        help="the paired CLI predates the nested SQL engine")
    parser.add_argument("--reference-nested-only", action="store_true",
                        help="pair core and nested workloads with a CLI predating compound SQL")
    parser.add_argument("--reference-complex-only", action="store_true",
                        help="pair the first 24 workloads with a CLI predating range indexes")
    base = parser.add_mutually_exclusive_group()
    base.add_argument("--reference", type=Path, help="alternate with this earlier CLI")
    base.add_argument("--baseline", type=Path, help="require an existing baseline JSON")
    base.add_argument("--record", action="store_true", help="replace the default local baseline")
    args = parser.parse_args()
    if (args.reference_core_only or args.reference_nested_only or args.reference_complex_only) and not args.reference:
        parser.error("limiting the paired suites requires --reference")
    if args.seed is None:
        if args.only is not None:
            parser.error("replaying a case requires --seed")
        args.seed = random.SystemRandom().randrange(2**32)
    if args.seed < 0 or args.cases < 1 or (args.only is not None and args.only < 0):
        parser.error("use a nonnegative seed and index and a positive case count")
    if args.only is not None and args.perf_only:
        parser.error("--only selects a correctness case")
    if (args.only is not None or args.verify_only) and (args.reference or args.baseline or args.record):
        parser.error("baseline options require a performance run")
    if not hasattr(os, "wait4"):
        parser.error("requires macOS or Linux")
    args.exe = args.exe.resolve(strict=True)
    if args.reference:
        args.reference = args.reference.resolve(strict=True)
    cache = Path(".zig-cache")
    cache.mkdir(exist_ok=True)
    if shutil.disk_usage(cache).free < 128 * 1024**2:
        parser.error("need 128 MiB of free space")
    if not args.perf_only:
        correctness(args.exe, args.seed, args.cases, args.only)
        if args.only is not None:
            return
        check_complex(args.exe, args.seed)
        check_calculated(args.exe, args.seed)
        check_call_order(args.exe)
        check_infile.check(args.exe, args.seed)
        check_resources.check(args.exe)
        check_replacement.check(args.exe)
        check_cancel.check(args.exe)
        check_wide.check(args.exe)
        check_reuse.check(args.exe)
        check_metadata.check(args.exe, args.seed)
        check_settings.check(args.exe, args.seed)
        check_ods.check(args.exe, args.seed)
        check_ods_report.check(args.exe, args.seed)
        check_parallel_sort.check(args.exe, args.seed)
        check_concat.check(args.exe, args.seed)
        check_merge.check(args.exe, args.seed)
        check_update.check(args.exe, args.seed)
        check_direct.check(args.exe, args.seed)
        check_outputs.check(args.exe, args.seed)
        check_arrays.check(args.exe, args.seed)
        check_records.check(args.exe, args.seed)
        check_delivery.check(args.exe)
        check_failed_replacement(args.exe)
        check_listing(args.exe)
        check_nested(args.exe)
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            check_group_query.compare(Path(tmp), args.exe)
            check_group_query.scale(Path(tmp), args.exe, 30000, 1999, 256)
    if not args.verify_only:
        performance(args)
        if not args.baseline:
            performance(args, NESTED_PERF, "nested-")
            performance(args, COMPLEX_PERF, "complex-")
            performance(args, RANGE_PERF, "range-")
            if args.reference and not (args.reference_core_only or args.reference_nested_only or args.reference_complex_only):
                for case in (check_update.timing_case(), check_direct.timing_case(),
                             check_outputs.timing_case(), check_arrays.timing_case(),
                             check_records.timing_case()):
                    compare_data_timing(args.exe, args.reference, args.runs, *case)


if __name__ == "__main__":
    main()
