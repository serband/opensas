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
from statistics import median
import sys
import tempfile

import check_group_query
from engine_queries import (COMPLEX, COMPLEX_PERF, ENGINE_ONLY, FIXED, NESTED,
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


if __name__ == "__main__":
    main()
