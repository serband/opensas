"""End-to-end verification of OpenSAS native query output on macOS and Linux."""
from contextlib import closing, contextmanager
import math
import os
import re
from pathlib import Path
import signal
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time

from bench_engine import layout
from engine_queries import Range, Remerge, TABLES, setup


def native_rows(path, fields, strings, expected=None):
    """Read the fixed, uncompressed little-endian test schema, checking counts first."""
    row = struct.Struct("<" + "".join("64s" if i in strings else "d" for i in range(fields)))
    with path.open("rb") as f:
        header, _, size, capacity, count, pages = layout(f, row.size)
        if expected is not None and count != expected:
            raise ValueError(f"expected {expected} observations, found {count}")
        # The ordinary writer places observations on the first mixed
        # metadata page. The streaming writer starts on the next page.
        meta = header[-size:]
        kind, blocks, pointers = struct.unpack_from("<HHH", meta, 32)
        # Numeric values precede strings physically, even when SELECT
        # projects a character key first. Follow the attribute offsets.
        offsets = []
        for i in range(pointers):
            ptr, length = struct.unpack_from("<QQ", meta, 40 + i * 24)
            if meta[ptr:ptr+4] != b"\xfc\xff\xff\xff":
                continue
            if length != 28 + 16 * fields:
                raise ValueError("wrong column count")
            for col in range(fields):
                offset, width, tag = struct.unpack_from("<QI2xB", meta, ptr + 16 + col * 16)
                if (width, tag) != ((64, 2) if col in strings else (8, 1)) or offset + width > row.size:
                    raise ValueError(f"wrong type or offset for column {col}")
                offsets.append((offset, struct.Struct("<64s" if tag == 2 else "<d")))
        if len(offsets) != fields:
            raise ValueError("missing column attributes")
        first = blocks - pointers if kind == 0x200 else 0
        if not 0 <= first <= count or pages != 1 + (count - first + capacity - 1) // capacity:
            raise ValueError("unexpected page count")
        seen = 0
        for page_no in range(pages):
            if not page_no:
                page, n, start = meta, first, 40 + pointers * 24
            else:
                page, n, start = f.read(size), min(capacity, count - seen), 40
                if len(page) != size or struct.unpack_from("<HH", page, 32) != (0x100, n):
                    raise ValueError("invalid or short native data page")
            for j in range(n):
                values = (fmt.unpack_from(page, start + j * row.size + off)[0]
                          for off, fmt in offsets)
                yield tuple(x.rstrip(b" ").decode() if isinstance(x, bytes)
                            else None if math.isnan(x) else x for x in values)
            seen += n
        if seen != count or f.read(1):
            raise ValueError("incomplete or trailing data")


@contextmanager
def dataset(exe, rows, seed):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp, closing(sqlite3.connect(":memory:")) as db:
        folder = Path(tmp)
        (folder / "setup.sas").write_text(setup(rows, seed))
        subprocess.run([exe, "--work-dir", ".", "setup.sas"], cwd=folder, check=True, timeout=45)
        db.execute("pragma temp_store=memory")
        db.execute("attach ':memory:' as o")
        db.create_function("mod", 2, math.fmod)
        for table, (names, strings) in TABLES.items():
            cols = names.split()
            db.execute(f"create table o.{table} ({','.join(cols)})")
            data = native_rows(folder / f"{table}.sas7bdat", len(cols), strings,
                               rows if table == "lines" else None)
            db.executemany(f"insert into o.{table} values ({','.join('?' for _ in cols)})", data)
            if not db.execute(f"select 1 from o.{table} limit 1").fetchone():
                raise ValueError(f"empty input {table}")
        yield folder, db


def reference(db, case):
    # Only the common subset. Keys in ON are present, order is total, and
    # expressions avoid dialect differences around SQL NULL vs SAS missing.
    sql = case.reference_sql if isinstance(case, (Remerge, Range)) else case.sql
    cursor = db.execute(sql.replace("calculated ", "").replace(" ne ", " <> "))
    rows = cursor.fetchall()
    # A scalar character query with no matching row yields SAS blank.
    if case.strings:
        rows = [tuple("" if v is None and i in case.strings else v
                      for i, v in enumerate(row)) for row in rows]
    return len(cursor.description), rows


def timeout(signum, frame):
    raise TimeoutError("OpenSAS query exceeded 30 seconds")


def resource_counts(log, *, required=True):
    """Read one completed session, allowing pre-counter comparison binaries."""
    lines = [line for line in log.splitlines() if line.startswith("OPENSAS_RESOURCES ")]
    if not lines and not required:
        return {}
    if len(lines) != 1:
        raise ValueError(f"expected one session resource record, got {lines}")
    counts = {k: int(v) for k, v in (field.split("=") for field in lines[0].split()[1:])}
    if (set(counts) != {"operator_peak", "metadata_peak", "temp_read", "temp_written", "work_peak", "work_live"}
            or min(counts.values()) < 0 or counts["work_live"] != 0):
        raise ValueError(f"invalid resource counts or unclosed WORK file: {counts}")
    return counts


def execute(folder, exe, program, *, strict=False):
    (folder / "job.sas").write_text(program)
    with tempfile.TemporaryFile(dir=folder) as log:
        previous = signal.signal(signal.SIGALRM, timeout)
        try:
            start = time.perf_counter_ns()
            with subprocess.Popen([exe, "--work-dir", ".", "job.sas"], cwd=folder,
                                  stderr=log, env=dict(os.environ, OPENSAS_PLAN="1", OPENSAS_RESOURCES="1",
                                                       OPENSAS_REQUIRE_ENGINE=str(int(strict)))) as proc:
                signal.alarm(30)
                try:
                    _, status, usage = os.wait4(proc.pid, 0)
                    proc.returncode = os.waitstatus_to_exitcode(status)
                except TimeoutError:
                    proc.kill()
                    raise
                finally:
                    signal.alarm(0)
            elapsed = (time.perf_counter_ns() - start) / 1e6
        finally:
            signal.signal(signal.SIGALRM, previous)
        log.seek(0)
        text = log.read().decode()
    if proc.returncode:
        raise RuntimeError(f"exit {proc.returncode}, {text[:1000]}")
    rss = usage.ru_maxrss // (1024 if sys.platform == "darwin" else 1)
    return text, elapsed, rss


def check_plan(log, sql, kib, count):
    traces = [line for line in log.splitlines() if line.startswith("OPENSAS_PLAN ")]
    if not kib:
        if traces:
            raise ValueError(f"ordinary plan expected, got {traces}")
        return {}
    if len(traces) != 1 or "fallback" in log or "materialized" in log:
        raise ValueError(f"expected one native plan, got {log[:700]}")
    plan = dict(x.split("=", 1) for x in traces[0].split()[1:])
    # Validate the root plan separately from child clauses. The generated
    # SQL has no parentheses in quoted strings. Count all nested levels.
    sql = " ".join(sql.lower().split())
    blocks = sql.count("(select ")
    set_ops = r"\b(?:union|except|intersect)\b"
    sets = len(re.findall(set_ops, sql))
    while "(select " in sql:
        start = sql.rindex("(select ")
        depth = 0
        for end in range(start, len(sql)):
            depth += (sql[end] == "(") - (sql[end] == ")")
            if not depth:
                break
        sql = sql[:start] + "@view" + sql[end+1:]
    scans = ("work", "staged") if "from @view" in sql else ("native",)
    if re.search(set_ops, sql):
        scans = ("set",)
        # All WHERE, GROUP BY and JOIN clauses belong to the arms.
        sql = "order by " if "order by " in sql else ""
    aggregates = r"\b(?:count|sum|min|max|avg|n|freq|std|var|stderr|css|cv|t)\("
    grouped = "group by" in sql or bool(re.search(aggregates, sql))
    if (plan["scan"] not in scans or plan["sink"] != "native"
            or int(plan.get("subqueries", 0)) != blocks
            or int(plan.get("sets", 0)) != sets
            or (int(plan.get("count_distinct", 0)) > 0) != bool(re.search(aggregates + r"(?:distinct|unique) ", sql))
            or int(plan["output"]) != count or int(plan["limit"]) != kib * 1024
            or not 0 < int(plan["peak"]) <= kib * 1024
            or int(plan.get("joins", 0)) != sql.count(" join ")
            or ("group" in plan) != grouped
            or (plan.get("having") == "true") != ("having " in sql)
            or (plan["distinct"] == "true") != ("select distinct " in sql)
            or (plan["filter"] == "where") != ("where " in sql)
            or (int(plan["order_keys"]) > 0) != ("order by " in sql)):
        raise ValueError(f"unexpected execution plan {plan}")
    return plan


def verify(folder, exe, case, kib, answer, *, tolerance=0, strict=False):
    fields, expected = answer
    options = f"options memsize={kib}k;" if kib else ""
    program = f"""libname o '..'; libname dest '.'; {options}
proc sql; create table dest.result as {case.sql}; quit;
%put OBS &sqlobs &sqlrc;
"""
    try:
        with tempfile.TemporaryDirectory(dir=folder) as tmp:
            log, elapsed, rss = execute(Path(tmp), exe, program, strict=strict)
            counts = [line for line in log.splitlines() if line.startswith("OBS ")]
            if counts != [f"OBS {len(expected)} 0"]:
                raise ValueError(f"expected {len(expected)} rows and SQLRC 0, got {counts}")
            plan = check_plan(log, case.sql, kib, len(expected))
            if kib and (plan.get("remerge") == "true") != isinstance(case, Remerge):
                raise ValueError(f"unexpected remerge decision {plan}")
            data = native_rows(Path(tmp) / "result.sas7bdat", fields, case.strings, len(expected))
            for pos, (got, want) in enumerate(zip(data, expected, strict=True), 1):
                if got != want:
                    if tolerance and all(a == b or (a is not None and b is not None and
                            math.isclose(a, b, rel_tol=tolerance, abs_tol=tolerance))
                            for a, b in zip(got, want, strict=True)):
                        continue
                    raise ValueError(f"row {pos} expected {want}, got {got}")
    except Exception as exc:
        raise RuntimeError(f"{case.name} at {kib or 'ordinary'}\n{program}{exc}") from exc
    io = sum(int(plan.get(key, 0)) for key in
             ("sort_write", "index_write", "group_write", "staged", "order_write",
              "subquery_write", "distinct_write", "remerge_write"))
    return dict(ms=round(elapsed, 3), rss_kib=rss, peak=int(plan.get("peak", 0)),
                resources=resource_counts(log, required=False),
                spill=io, rows=len(expected), group=plan.get("group", "-"),
                remerge=plan.get("remerge") == "true",
                ranges=int(plan.get("ranges", 0)), shortcuts=int(plan.get("shortcuts", 0)),
                indexed=int(plan.get("indexed", 0)), calls=int(plan.get("calls", 0)),
                reused_projections=int(plan.get("reused_projections", 0)),
                reused_indexes=int(plan.get("reused_indexes", 0)),
                nested_write=int(plan.get("subquery_write", 0)),
                distinct_write=int(plan.get("distinct_write", 0)),
                remerge_write=int(plan.get("remerge_write", 0)))
