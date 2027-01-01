"""Exercise the shared grouped plan. Uses the synthetic native fixture from bench_engine."""
import argparse
import json
import math
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import time

from bench_engine import generate, layout

SQL_RESULT = struct.Struct("<8d")
RESULT = struct.Struct("<9d")


def verify(path, n, groups, sql=False):
    record = SQL_RESULT if sql else RESULT
    keys = range(groups) if n >= groups else range(1, n + 1)
    with path.open("rb") as f:
        _, _, page, capacity, count, pages = layout(f, record.size)
        if count != len(keys) or pages != 1 + (count + capacity - 1) // capacity:
            raise ValueError(f"wrong descriptor: {count} groups, {pages} pages")
        seen = 0
        for _ in range(1, pages):
            data = f.read(page)
            tag, rows = struct.unpack_from("<HH", data, 32)
            if tag != 0x100 or len(data) != page or rows != min(capacity, count - seen):
                raise ValueError("incomplete result page")
            for r in range(rows):
                k = keys[seen]
                ids = range(k or groups, n + 1, groups)
                total = 0
                lo, hi = 101, -1
                for i in ids:
                    value = i % 101
                    total += value
                    lo, hi = min(lo, value), max(hi, value)
                actual = record.unpack_from(data, 40 + r * record.size)
                if sql:  # SQL omits the NWAY _TYPE_ column
                    actual = (actual[0], 1, *actual[1:])
                exact = (k, 1, len(ids), len(ids), total, lo, hi)
                if actual[:7] != exact or actual[8] != 0 or not math.isclose(
                    actual[7], total / len(ids), rel_tol=1e-12, abs_tol=1e-12
                ):
                    raise ValueError(f"bad result at group {k}: {actual}")
                seen += 1
        if seen != count or f.read(1):
            raise ValueError("incomplete or trailing output")
        return count


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, default=Path("zig-out/bin/opensas"))
    parser.add_argument("--rows", type=int, default=100_000)
    parser.add_argument("--groups", type=int, default=997)
    parser.add_argument("--kib", type=int, default=2048)
    parser.add_argument("--proc", choices=("summary", "means", "sql"), default="summary")
    parser.add_argument("--expect", choices=("hash", "sorted"))
    args = parser.parse_args()
    if args.rows < 0 or args.groups < 1 or args.kib < 1 or not hasattr(os, "wait4"):
        parser.error("requires macOS/Linux, nonnegative rows, positive groups and KiB")
    exe = args.exe.resolve(strict=True)
    cache = Path(".zig-cache")
    cache.mkdir(exist_ok=True)
    if shutil.disk_usage(cache).free < args.rows * 512 + 64 * 1024**2:
        parser.error("insufficient disk space")
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        folder = Path(tmp).resolve()
        generate(folder, exe, args.rows, args.groups)
        if args.proc == "sql":
            query = ("proc sql; create table o.dst as select k, count(*) as freq, count(measure) as nn, "
                     "sum(measure) as ss, min(measure) as lo, max(measure) as hi, avg(measure) as avg, "
                     "nmiss(measure) as nm from o.src group by k; quit;")
        else:
            query = (f"proc {args.proc} data=o.src nway noprint; class k; var measure; "
                     "output out=o.dst n=nn sum=ss min=lo max=hi mean=avg nmiss=nm; run;")
        (folder / "group.sas").write_text(f"libname o '.'; options memsize={args.kib}k; " + query)
        with (folder / "job.log").open("w+") as log:
            start = time.perf_counter()
            with subprocess.Popen([exe, "--work-dir", ".", "group.sas"], cwd=folder,
                                  env=dict(os.environ, OPENSAS_PLAN="1"), stderr=log) as proc:
                _, status, usage = os.wait4(proc.pid, 0)
                proc.returncode = os.waitstatus_to_exitcode(status)
            seconds = time.perf_counter() - start
            log.seek(0)
            messages = log.read()
        if proc.returncode or (folder / "dst.csv").exists() or not messages.startswith("OPENSAS_PLAN scan="):
            raise RuntimeError(f"failed or did not use the engine: {messages!r}")
        stats = {}
        for item in messages.split()[1:]:
            name, value = item.split("=")
            stats[name] = int(value) if value.isdigit() else value
        if args.expect and args.expect != stats["group"]:
            raise ValueError(f"unexpected strategy: {stats}")
        checked = verify(folder / "dst.sas7bdat", args.rows, args.groups, args.proc == "sql")
        if (stats["groups"] != checked or stats["rows"] != args.rows or stats["selected"] != args.rows
                or stats["peak"] > args.kib * 1024 or stats["limit"] != args.kib * 1024):
            raise ValueError(f"invalid measurements: {stats}")
        rss = usage.ru_maxrss * (1 if sys.platform == "darwin" else 1024)
        print(json.dumps(dict(proc=args.proc, groups_verified=checked, seconds=round(seconds, 4),
                              peak_rss_bytes=rss, input_bytes=(folder / "src.sas7bdat").stat().st_size,
                              **stats)))


if __name__ == "__main__":
    main()
