"""Run DATA, SORT and SUMMARY through WORK and validate both saved tables."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

from engine_verify import resource_counts
from bench_engine import ROW, generate, verify, verify_totals


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, default=Path("zig-out/bin/opensas"))
    parser.add_argument("--rows", type=int, default=100000)
    parser.add_argument("--mib", type=int, default=2)
    args = parser.parse_args()
    if args.rows < 0 or args.mib < 1 or not hasattr(os, "wait4"):
        parser.error("requires macOS/Linux, a nonnegative row count and positive MiB")
    exe = args.exe.resolve(strict=True)
    cache = Path(".zig-cache")
    cache.mkdir(exist_ok=True)
    if shutil.disk_usage(cache).free < 8 * args.rows * ROW.size + 64 * 1024**2:
        parser.error("insufficient space for inputs, outputs and spill")
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        root = Path(tmp).resolve()
        work = root / "private"
        work.mkdir()
        (work / "keep.txt").write_text("unrelated")
        generate(root, exe, args.rows)
        (root / "work.sas").write_text(f"""
libname o '.';
options memsize={args.mib}m;
data work.stage; set o.src; where mod(id,2)=1; measure=measure+7; run;
proc sort data=stage; by k; run;
proc summary data=WORK.stage nway; class k; var measure;
  output out=totals n=nn sum=total;
run;
data o.totals; set work.totals; run;
data o.dst; set stage; run;
""")
        n = (args.rows + 1) // 2
        limit = args.mib * 1024**2
        must_spill = n * ROW.size > min(limit // 8, 256 * 1024)
        with (root / "log").open("w+") as log:
            start = time.perf_counter()
            with subprocess.Popen([exe, "--work-dir", "private", "work.sas"], cwd=root,
                                  env=dict(os.environ, OPENSAS_PLAN="1", OPENSAS_RESOURCES="1",
                                           OPENSAS_REQUIRE_ENGINE=str(int(must_spill))), stderr=log) as proc:
                _, status, usage = os.wait4(proc.pid, 0)
                proc.returncode = os.waitstatus_to_exitcode(status)
            seconds = time.perf_counter() - start
            log.seek(0)
            lines = log.read().splitlines()
        if proc.returncode or list(work.iterdir()) != [work / "keep.txt"] or (work / "keep.txt").read_text() != "unrelated":
            raise RuntimeError(f"job or cleanup failed: {lines}")
        if (root / "stage.sas7bdat").exists() or (root / "stage.csv").exists():
            raise RuntimeError("a WORK member escaped into the current directory")

        def traces(tag):
            return [dict(item.split("=", 1) for item in line.split()[1:])
                    for line in lines if line.startswith(tag + " ")]

        members = traces("OPENSAS_WORK")
        plans = traces("OPENSAS_PLAN")
        disk = members and members[0]["storage"] == "disk"
        # Resident WORK goes through the ordinary dispatcher before the
        # budgeted in-memory sort. Only that specific handoff is allowed.
        if not disk:
            if plans[1:2] != [dict(fallback="ordinary", op="sort", reason="resident_sort")]:
                raise ValueError(f"unexpected resident SORT dispatch: {plans}")
            del plans[1]
            if n > 1 and (plans[1].get("op"), plans[1].get("scan")) != ("sort", "memory"):
                raise ValueError(f"resident SORT missing: {plans}")
        if (len(members) != (3 if disk else 2) or any(m["storage"] == "materialized" for m in members)
                or len(plans) != (5 if n > 1 else 4)
                or any("fallback" in p or int(p["peak"]) > limit for p in plans)):
            raise ValueError(f"unexpected engine operations or WORK outputs: {lines}")
        for member in members[:-1]:
            if int(member["rows"]) != n or int(member["width"]) != ROW.size:
                raise ValueError(member)
            if must_spill and member["storage"] != "disk":
                raise ValueError(f"large table stayed in memory: {member}")
        for member in members:
            written = int(member["rows"]) * int(member["width"]) if member["storage"] == "disk" else 0
            if int(member["written"]) != written:
                raise ValueError(member)
        sources = [members[-2], members[-1], members[-2]]
        if n > 1:
            sources.insert(0, members[0])
        for plan, member in zip(plans[1:], sources, strict=True):
            if plan["scan"] != ("work" if member["storage"] == "disk" else "memory"):
                raise ValueError(f"unexpected scan: {plan}")
        verify(root / "dst.sas7bdat", args.rows, pipeline=True)
        groups = verify_totals(root / "totals.sas7bdat", args.rows)
        if int(members[-1]["rows"]) != groups:
            raise ValueError(members[-1])
        counts = resource_counts("\n".join(lines))
        if not 0 < counts["operator_peak"] <= limit or not counts["metadata_peak"]:
            raise ValueError(counts)
        if disk and (counts["work_peak"] < n * ROW.size * 2
                     or counts["temp_written"] < n * ROW.size * 2
                     or counts["temp_read"] < n * ROW.size * 3):
            raise ValueError(f"missing overlapping WORK or I/O: {counts}")
        rss = usage.ru_maxrss * (1 if sys.platform == "darwin" else 1024)
        print(json.dumps(dict(input_rows=args.rows, sorted_rows_verified=n, groups_verified=groups,
                              memsize_mib=args.mib, peak_rss_bytes=rss, seconds=round(seconds, 4),
                              resources=counts, members=members, plans=plans)))


if __name__ == "__main__":
    main()
