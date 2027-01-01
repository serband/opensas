"""Check every native result row of a projected SQL scan or disk-backed join."""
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

from bench_engine import GROUPS, generate, layout

PAIR = struct.Struct("<dd")


def verify(path, n, join, reverse, chain):
    # At most GROUPS * 6 combinations, independently of the input size.
    # Use -1 to order a numeric missing before the five possible amounts.
    if chain:
        pairs = set()
        for i in range(1, n + 1):
            src = n + 1 - i if reverse else i
            pairs.add((i % GROUPS, (src % 101) % 5 + 7 if src % 2 else -1))
        ordered = sorted(pairs, key=lambda pair: (-pair[0], pair[1]))
    expected = n if join else (n + 1) // 2
    if chain:
        expected = len(ordered)
    with path.open("rb") as f:
        _, _, page, capacity, count, pages = layout(f, PAIR.size)
        if count != expected or pages != 1 + (count + capacity - 1) // capacity:
            raise ValueError(f"incorrect output size ({count} rows)")
        seen = 0
        for _ in range(1, pages):
            block = f.read(page)
            tag, rows = struct.unpack_from("<HH", block, 32)
            if len(block) != page or tag != 0x100 or rows != min(capacity, count - seen):
                raise ValueError("bad page")
            for r in range(rows):
                ident, amount = PAIR.unpack_from(block, 40 + r * PAIR.size)
                if chain:
                    i, value = ordered[seen]
                else:
                    i = seen + 1 if join else 2 * seen + 1
                    src = n + 1 - i if reverse else i
                    value = src % 101 + 7 if src % 2 else -1
                if ident != i or (amount != value if value != -1 else not math.isnan(amount)):
                    raise ValueError(f"incorrect row {seen+1}: {ident} {amount}")
                seen += 1
        if seen != count or f.read(1):
            raise ValueError("incomplete or trailing data")
    return seen


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, default=Path("zig-out/bin/opensas"))
    parser.add_argument("--rows", type=int, default=100000)
    parser.add_argument("--kib", type=int, default=512)
    parser.add_argument("--join", action="store_true")
    parser.add_argument("--chain", action="store_true",
                        help="join three tables, remove duplicates and order by two keys")
    parser.add_argument("--expect-spill", action="store_true")
    args = parser.parse_args()
    if args.chain:
        args.join = True
    if args.rows < 0 or args.kib < 1 or not hasattr(os, "wait4") or (args.expect_spill and not args.join):
        parser.error("use a nonnegative row count, a positive KiB limit and --join for spill checks")
    exe = args.exe.resolve(strict=True)
    cache = Path(".zig-cache")
    cache.mkdir(exist_ok=True)
    if shutil.disk_usage(cache).free < args.rows * 320 + 64 * 1024**2:
        parser.error("insufficient free space")
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        root = Path(tmp)
        generate(root, exe, args.rows)
        dst = "stage" if args.join else "o.dst"
        key = f"{args.rows + 1}-id as id" if args.expect_spill else "id"
        measure = "mod(measure,5)" if args.chain else "measure"
        job = f"""
libname o '.';
options memsize={args.kib}k;
proc sql noprint;
  create table {dst} as select {key}, {measure}+7 as amount
  from o.src where mod(id,2)=1;
quit;
"""
        if args.chain:
            job += f"""
proc sql;
  create table o.dst as select distinct mod(l.id,{GROUPS}) as bucket, c.amount
  from o.src l left join stage r on l.id=r.id
  left join stage c on r.id=c.id
  order by bucket desc, 2;
quit;
"""
        elif args.join:
            job += """
proc sql;
  create table o.dst as select l.id, r.amount
  from o.src as l left join stage as r on l.id=r.id;
quit;
"""
        (root / "query.sas").write_text(job)
        with (root / "log").open("w+") as log:
            with subprocess.Popen([exe, "--work-dir", ".", "query.sas"], cwd=root, stderr=log,
                                  env=dict(os.environ, OPENSAS_PLAN="1")) as proc:
                _, status, usage = os.wait4(proc.pid, 0)
                proc.returncode = os.waitstatus_to_exitcode(status)
            log.seek(0)
            messages = log.read()
        if proc.returncode or "fallback" in messages or "materialized" in messages or (root / "dst.csv").exists():
            raise RuntimeError(messages)
        plans = []
        for line in messages.splitlines():
            if line.startswith("OPENSAS_PLAN "):
                fields = (part.split("=", 1) for part in line.split()[1:])
                plans.append({k: int(v) if v.isdigit() else v for k, v in fields})
        expected = ["select", "join"] if args.join else ["select"]
        if ([p["op"] for p in plans] != expected or plans[0]["columns"] != 2 or
                plans[0]["output"] != (args.rows + 1) // 2 or
                any(p["rows"] != args.rows or p["peak"] > args.kib * 1024 for p in plans) or
                (args.expect_spill and (plans[-1]["index_write"] == 0 or plans[-1]["right"] != "work"))):
            raise RuntimeError(messages)
        last = plans[-1]
        if args.chain and (last["joins"] != 2 or last["distinct"] != "true" or last["order_keys"] != 2
                           or last["output"] + last["duplicates"] != args.rows
                           or (args.expect_spill and last["order_write"] == 0)):
            raise RuntimeError(messages)
        if args.chain and args.rows >= 100000 and args.kib == 256:
            if not args.expect_spill and (last["index_write"] or last["sort_write"] or last["reused_work"] != "true"):
                raise RuntimeError("ordered WORK was copied")
            if last["index_read"] > 32 * args.rows:
                raise RuntimeError("unexpected repeated page reads on unmatched keys")
        checked = verify(root / "dst.sas7bdat", args.rows, args.join, args.expect_spill, args.chain)
        if checked != last["output"]:
            raise RuntimeError(messages)
        print(json.dumps(dict(rows_verified=checked, plans=plans,
                              rss_kib=usage.ru_maxrss // (1024 if sys.platform == "darwin" else 1))))


if __name__ == "__main__":
    main()
