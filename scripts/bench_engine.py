"""Bounded-memory smoke/scale test for native disk-to-disk SORT on macOS/Linux.

Use the CLI to write an empty template, then append fixed-width data pages in
Python. Only the SAS job is timed. Verify its output independently in
one pass. This is intentionally specific to OpenSAS's 64-bit little-endian
writer and the four columns below, not a general SAS7BDAT reader.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import time

ROW = struct.Struct("<ddd64s")
GROUPS = 997


def layout(f, expected_width=ROW.size):
    header = f.read(288)
    if header[32] != 0x33 or header[35] != 0x33 or header[37] != 1:
        raise ValueError("expected the 64-bit little-endian writer")
    size, page, pages = struct.unpack_from("<IIQ", header, 200)
    if not 288 <= size <= 65536 or not 4096 <= page <= 65536:
        raise ValueError("unexpected header or page size")
    buf = bytearray(header + f.read(size + page - len(header)))
    offset = buf.index(b"\xf7" * 4, size)
    width, n = struct.unpack_from("<QQ", buf, offset + 40)
    capacity = struct.unpack_from("<H", buf, offset + 766)[0]
    if width != expected_width or not 0 < capacity <= (page - 40) // width:
        raise ValueError("unexpected template layout")
    return buf, offset, page, capacity, n, pages


def payload(i):
    return f"row-{i:012d}".encode().ljust(64)


def generate(folder, exe, n, groups=GROUPS):
    program = folder / "template.sas"
    program.write_text("libname o '.'; data o.src; length id k measure 8 payload $64; stop; run;")
    subprocess.run([exe, program.name], cwd=folder, check=True)
    with (folder / "src.sas7bdat").open("rb") as f:
        buf, offset, page, capacity, existing, pages = layout(f)
    if existing or pages != 1:
        raise ValueError("template should contain only one metadata page")
    count = (n + capacity - 1) // capacity
    mask = struct.unpack_from("<I", buf, 328)[0]
    struct.pack_into("<Q", buf, 208, count + 1)
    for pos in (48, 776):
        struct.pack_into("<Q", buf, offset + pos, n)
    if n:
        struct.pack_into("<4Q", buf, offset + 544, 2, 1, count + 1, (n - 1) % capacity + 1)
    with (folder / "src.sas7bdat").open("wb") as f:
        f.write(buf)
        for pg in range(count):
            data = bytearray(page)
            start = pg * capacity
            rows = min(capacity, n - start)
            struct.pack_into("<I", data, 0, mask ^ (pg + 2))
            free = page - 40 - rows * ROW.size - (rows + 7) // 8
            struct.pack_into("<QHH", data, 24, free, 0x100, rows)
            for r in range(rows):
                i = start + r + 1
                ROW.pack_into(data, 40 + r * ROW.size, i, i % groups, i % 101, payload(i))
            f.write(data)


def verify(path, n, pipeline=False):
    # Compute the exact stable permutation analytically, without a reference sort.
    total = n
    expected = (i for k in range(GROUPS) for i in range(k or GROUPS, total + 1, GROUPS))
    if pipeline:
        expected = (i for i in expected if i % 2)
        n = (n + 1) // 2
    seen = 0
    with path.open("rb") as f:
        _, _, page, capacity, declared, pages = layout(f)
        if declared != n or pages != 1 + (n + capacity - 1) // capacity:
            raise ValueError(f"unexpected counts: {declared} rows, {pages} pages")
        for pg in range(1, pages):
            data = f.read(page)
            if len(data) != page:
                raise ValueError(f"short page {pg}")
            tag, rows = struct.unpack_from("<HH", data, 32)
            if tag != 0x100 or rows != min(capacity, n - seen):
                raise ValueError(f"bad DATA page {pg}")
            for r in range(rows):
                i = next(expected)
                measure = i % 101 + (7 if pipeline else 0)
                if ROW.unpack_from(data, 40 + r * ROW.size) != (i, i % GROUPS, measure, payload(i)):
                    raise ValueError(f"wrong row at position {seen + 1}, expected id={i}")
                seen += 1
        if seen != n or f.read(1):
            raise ValueError("incomplete or trailing output")


def verify_totals(path, n):
    # The odd IDs survive WHERE. Compute counts and sums from the original
    # formula so the reference never uses the transformation or sort output.
    expected = {}
    for i in range(1, n + 1, 2):
        k = i % GROUPS
        count, total = expected.get(k, (0, 0))
        expected[k] = (count + 1, total + i % 101 + 7)
    keys = sorted(expected)
    result = struct.Struct("<5d")
    with path.open("rb") as f:
        _, _, page, capacity, count, pages = layout(f, result.size)
        if count != len(keys) or pages != 1 + (count + capacity - 1) // capacity:
            raise ValueError("incorrect SUMMARY counts")
        seen = 0
        for _ in range(1, pages):
            data = f.read(page)
            tag, rows = struct.unpack_from("<HH", data, 32)
            if len(data) != page or tag != 0x100 or rows != min(capacity, count - seen):
                raise ValueError("incorrect SUMMARY page")
            for r in range(rows):
                k = keys[seen]
                freq, total = expected[k]
                if result.unpack_from(data, 40 + r * result.size) != (k, 1, freq, freq, total):
                    raise ValueError(f"incorrect SUMMARY group {k}")
                seen += 1
        if seen != count or f.read(1):
            raise ValueError("incomplete or trailing SUMMARY output")
        return count


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--exe", type=Path, default=Path("zig-out/bin/opensas"))
    p.add_argument("--rows", type=int, default=100_000)
    p.add_argument("--mib", type=int, default=2)
    p.add_argument("--pipeline", action="store_true", help="filter, derive, sort and summarize in one job")
    args = p.parse_args()
    if args.rows < 0 or args.mib < 1:
        p.error("use a nonnegative row count and positive MiB")
    if not hasattr(os, "wait4"):
        p.error("per-process RSS measurement requires wait4")
    exe = args.exe.resolve(strict=True)
    cache = Path(".zig-cache")
    cache.mkdir(exist_ok=True)
    if shutil.disk_usage(cache).free < 8 * args.rows * ROW.size + 64 * 1024**2:
        p.error("insufficient space for input, output and spill")
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        folder = Path(tmp).resolve()
        generate(folder, exe, args.rows)
        program = f"libname o '.'; options memsize={args.mib}m; "
        source = "src"
        count = args.rows
        if args.pipeline:
            program += "data o.stage; set o.src; where mod(id,2)=1; measure=measure+7; run; "
            source = "stage"
            count = (count + 1) // 2
        program += f"proc sort data=o.{source} out=o.dst; by k; run; "
        if args.pipeline:
            program += ("proc summary data=o.dst nway; class k; var measure; "
                        "output out=o.totals n=nn sum=total; run;")
        (folder / "sort.sas").write_text(program)
        env = dict(os.environ, OPENSAS_SORT_STATS="1", OPENSAS_STEP_STATS="1", OPENSAS_PLAN="1")
        with (folder / "sort.log").open("w+") as log:
            start = time.perf_counter()
            with subprocess.Popen([exe, "--work-dir", ".", "sort.sas"], cwd=folder, env=env, stderr=log) as proc:
                _, status, usage = os.wait4(proc.pid, 0)
                proc.returncode = os.waitstatus_to_exitcode(status)
            seconds = time.perf_counter() - start
            log.seek(0)
            messages = log.read()
        if proc.returncode or (folder / "dst.csv").exists():
            raise RuntimeError(f"sort failed or fell back to the ordinary writer: {messages}")
        stats = [line for line in messages.splitlines() if line.startswith("OPENSAS_SORT ")]
        if len(stats) != 1:
            raise RuntimeError(f"expected exactly one streaming sort, got {messages!r}")
        counters = {name: int(value) for name, value in
                    (field.split("=") for field in stats[0].split()[1:])}
        if counters["rows"] != count or counters["pool_peak"] > args.mib * 1024**2:
            raise ValueError(f"unexpected sort counters: {counters}")
        plans = [dict(field.split("=") for field in line.split()[1:])
                 for line in messages.splitlines() if line.startswith("OPENSAS_PLAN ")]
        expected = [("data", args.rows), ("sort", count), ("group", count)] if args.pipeline else [("sort", count)]
        if len(plans) != len(expected):
            raise ValueError(f"unexpected plan count: {messages!r}")
        for plan, (op, rows) in zip(plans, expected):
            if (plan.get("op", "group" if "group" in plan else None) != op
                    or plan.get("scan") != "native" or plan.get("sink") != "native"
                    or int(plan["rows"]) != rows or int(plan["limit"]) != args.mib * 1024**2
                    or int(plan["peak"]) > int(plan["limit"])
                    or int(plan["batches"]) < (rows + 1023) // 1024):
                raise ValueError(f"unexpected {op} plan: {plan}")
            counters[op + "_peak"] = int(plan["peak"])
            counters[op + "_batches"] = int(plan["batches"])
        if args.pipeline:
            if int(plans[0]["selected"]) != count or int(plans[0]["output"]) != count:
                raise ValueError(f"unexpected DATA result: {plans[0]}")
            groups = verify_totals(folder / "totals.sas7bdat", args.rows)
            if int(plans[-1]["groups"]) != groups:
                raise ValueError(f"unexpected group count: {plans[-1]}")
            counters.update(groups_verified=groups, group_strategy=plans[-1]["group"])
            steps = [line for line in messages.splitlines() if line.startswith("OPENSAS_STEP ")]
            if len(steps) != 1 or not steps[0].startswith("OPENSAS_STEP rows_in="):
                raise RuntimeError(f"expected one streaming DATA step, got {messages!r}")
            step = dict(field.split("=") for field in steps[0].split()[1:])
            if int(step["rows_in"]) != args.rows or int(step["rows_out"]) != count:
                raise ValueError(f"unexpected step counters: {step}")
            counters.update(input_rows=args.rows, step_buffers=int(step["buffer_bytes"]))
            # A fresh OpenSAS session must also decode the saved output.
            # Select a single known row to avoid a second large copy.
            (folder / "read.sas").write_text(
                f"libname o '.'; options memsize={args.mib}m; "
                "data o.check; set o.dst; where id=1; run;"
            )
            read = subprocess.run([exe, "read.sas"], cwd=folder, env=env, check=True,
                                  capture_output=True, text=True)
            if f"OPENSAS_STEP rows_in={count} rows_out={min(count, 1)} " not in read.stderr:
                raise ValueError(f"fresh read failed: {read.stderr!r}")
            verify(folder / "check.sas7bdat", min(count, 1), pipeline=True)
        verify(folder / "dst.sas7bdat", args.rows, args.pipeline)
        rss = usage.ru_maxrss * (1 if sys.platform == "darwin" else 1024)
        print(json.dumps(dict(rows_verified=count, memsize_mib=args.mib,
                              input_bytes=(folder / "src.sas7bdat").stat().st_size,
                              seconds=round(seconds, 4), rows_per_second=round(args.rows / seconds),
                              peak_rss_bytes=rss, **counters)))


if __name__ == "__main__":
    main()
