"""Compare grouped SQL across ordinary, hash and spilled execution.

Small cases compare every printed row and SQL count. The scale case has
an independent reference and reads native result pages directly, so it
never runs the materializing interpreter on the large input.
"""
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

from bench_engine import generate, layout


def run(folder, exe, program, expected=0, work="."):
    (folder / "job.sas").write_text("libname o '.';\n" + program)
    with (folder / "log").open("w+") as log:
        with subprocess.Popen([exe, "--work-dir", work, "job.sas"], cwd=folder,
                              stderr=log, env=dict(os.environ, OPENSAS_PLAN="1")) as proc:
            _, status, usage = os.wait4(proc.pid, 0)
            proc.returncode = os.waitstatus_to_exitcode(status)
        log.seek(0)
        messages = log.read()
    if proc.returncode != expected:
        raise RuntimeError(messages[:1500])
    plans = []
    for line in messages.splitlines():
        if line.startswith("OPENSAS_PLAN ") and " group=" in line:
            fields = (part.split("=", 1) for part in line.split()[1:])
            plans.append({k: int(v) if v.isdigit() else v for k, v in fields})
    return messages, plans, usage.ru_maxrss // (1024 if sys.platform == "darwin" else 1)


def output_rows(log):
    return [s.rstrip() for s in log.splitlines() if s.startswith(("COUNTS ", "ROW "))]


def compare(folder, exe):
    run(folder, exe, """
data o.a;
  length grp $4;
  do id=1 to 3100;
    k=mod(id,37); x=mod(id,19); grp='B';
    if mod(id,3)=0 then grp=' ';
    if mod(id,4)=0 then grp='A';
    if mod(id,7)=0 then x=.;
    if mod(id,13)=0 then k=.A;
    if mod(id,17)=0 then k=.;
    if mod(id,23)=0 then k=._;
    output;
  end;
run;
data o.b;
  length code $8;
  do id=3 to 3120;
    code='P'; if mod(id,5)=0 then code=' ';
    v=mod(id,29); output;
    if mod(id,31)=0 then output;
  end;
run;
""")
    queries = [
        "select k,grp,count(*) as n,sum(x) as sx,nmiss(x) as nm from o.a "
        "where id>2 group by k,grp having count(x)>0 order by k desc,grp",
        "select grp,count(*) as n from o.a where x>1 group by grp "
        "having sum(x)>300 and grp is not missing order by 1",
        "select k,count(*) as n from o.a where id<0 group by k having count(*)>0",
        "select a.k,b.code,count(*) as nr,count(b.code) as nc,sum(a.x) as sx,avg(b.v) as av "
        "from o.a a left join o.b b on a.id=b.id where a.id>1 group by a.k,b.code "
        "having calculated nr>1 and max(b.v)>0 order by sx desc,1,2",
        "select a.id,b.code,count(*) as nr,sum(b.v) as sv,nmiss(a.x) as nm "
        "from o.a a full join o.b b on a.id=b.id where b.v>3 or b.v is missing "
        "group by a.id,b.code having count(*)>=1 order by 1,2",
        "select b.id,count(*) as nr,sum(b.v) as sv from o.a a right join o.b b on a.id=b.id "
        "group by b.id having count(a.x)=0 order by sv desc,1",
        "select a.id,b.code,sum(a.x*b.v) as total,count(c.id) as nc "
        "from o.a a join o.b b on a.id=b.id left join o.a c on b.id=c.id "
        "where a.x is not missing group by 1,2 having calculated total>=1 order by total desc,1,2",
        "select distinct count(*) as nr from o.a where id>2 group by k,grp having count(*)>1 order by 1",
    ]
    spilled = 0
    for i, query in enumerate(queries):
        reference = None
        for mode, options in [("ordinary", ""), ("hash", "options memsize=8m;"),
                              ("small", "options memsize=256k;")]:
            job = (options + "proc sql; create table result as " + query + ";quit;\n"
                   "%put COUNTS &sqlobs &sqlrc; data _null_;set result;put 'ROW ' _all_;run;")
            log, plans, _ = run(folder, exe, job)
            rows = output_rows(log)
            if not rows or rows[0] != f"COUNTS {len(rows)-1} 0":
                raise ValueError((i, mode, rows[:2], log[:450]))
            if mode == "ordinary":
                if plans:
                    raise ValueError("reference used a grouped plan")
                reference = rows
                continue
            if len(plans) != 1 or plans[0]["peak"] > plans[0]["limit"]:
                raise ValueError((i, mode, log[:650]))
            p = plans[0]
            if mode == "hash" and p["group"] != "hash":
                raise ValueError((i, p))
            spilled += p["group_write"] > 0
            if rows != reference:
                diff = next(((a, b) for a, b in zip(rows, reference) if a != b), None)
                raise ValueError((i, mode, diff))
    if not spilled:
        raise ValueError("no differential case exercised a disk spill")
    rewritten = check_rewrite(folder, exe)
    print(json.dumps(dict(compared=len(queries), spills=spilled,
                          rewritten_rows=rewritten, spill_failure_checked=True)))


def check_rewrite(folder, exe):
    # The same groups must survive a rewrite that moves the aggregate
    # out of HAVING and filters the completed result in a second step.
    log, plans, _ = run(folder, exe, """
options memsize=256k;
proc sql;
  create table totals as select id,sum(x) as sx from o.a where k>0 group by id;
quit;
proc sql;
  create table result as select id,sx from totals where sx>2 order by sx desc,id;
quit;
%put COUNTS &sqlobs &sqlrc;
data _null_;set result;put 'ROW ' _all_;run;
""")
    direct = ("options memsize=256k;proc sql;create table result as "
              "select id,sum(x) as sx from o.a where k>0 group by id "
              "having sum(x)>2 order by sx desc,id;quit;")
    other, direct_plans, _ = run(folder, exe, direct + """
%put COUNTS &sqlobs &sqlrc;
data _null_;set result;put 'ROW ' _all_;run;
""")
    if len(plans) != 1 or len(direct_plans) != 1 or "fallback" in log + other:
        raise ValueError((log[:650], other[:650]))
    expected = output_rows(log)
    actual = output_rows(other)
    if len(expected) < 2 or expected[0] != f"COUNTS {len(expected)-1} 0" or expected != actual:
        raise ValueError("HAVING disagrees with filtering completed groups")

    # A failed spill must never publish a partial native destination.
    before = set(folder.iterdir())
    failed, _, _ = run(folder, exe, direct.replace("table result", "table o.failed"),
                       expected=1, work="nonexistent")
    if "SpillIoError" not in failed or "fallback" in failed or set(folder.iterdir()) != before:
        raise ValueError(failed[:650])
    return len(actual) - 1


# Native little-endian layout produced by the OpenSAS CLI.
RESULT = struct.Struct("<7d")
QUERY = """
proc sql;
  create table dim as select id,measure+7 as v from o.src where mod(id,3) ne 0;
quit;
proc sql;
  create table o.dst as select a.k as bucket,mod(a.id,2) as parity,
    count(*) as nr,count(b.v) as nb,sum(a.measure) as sm,sum(b.v) as sb,max(c.v) as peak
  from o.src a left join dim b on a.id=b.id left join dim c on b.id=c.id
  where mod(a.id,5) ne 0 group by a.k,calculated parity
  having calculated nr>=2 and sum(b.v)>0 and min(a.measure)<8
  order by sm desc,1,2;
quit;
%put COUNTS &sqlobs &sqlrc;
"""


def scale(folder, exe, n, groups, kib):
    generate(folder, exe, n, groups)
    log, plans, rss = run(folder, exe, f"options memsize={kib}k;" + QUERY)
    if len(plans) != 1 or "fallback" in log or "materialized" in log:
        raise ValueError(log[:900])
    p = plans[0]
    if (p["peak"] > kib * 1024 or p["joins"] != 2 or p["group_keys"] != 2
            or p["selected"] != n - n // 5 or p["rows"] != n):
        raise ValueError(p)
    states = {}
    for i in range(1, n + 1):
        if i % 5 == 0:
            continue
        row = states.setdefault((i % groups, i % 2), [0, 0, 0, 0, -1, 101])
        x = i % 101
        row[0] += 1
        row[2] += x
        row[5] = min(row[5], x)
        if i % 3:
            row[1] += 1
            row[3] += x + 7
            row[4] = max(row[4], x + 7)
    want = [(*key, *v[:5]) for key, v in states.items() if v[0] >= 2 and v[3] > 0 and v[5] < 8]
    want.sort(key=lambda r: (-r[4], r[0], r[1]))
    if (p["groups"] != len(states) or p["kept"] != len(want) or p["output"] != len(want)
            or f"COUNTS {len(want)} 0" not in log.splitlines()):
        raise ValueError((len(states), len(want), p))
    with (folder / "dst.sas7bdat").open("rb") as f:
        _, _, page, capacity, count, pages = layout(f, RESULT.size)
        if count != len(want) or pages != 1 + math.ceil(count / capacity):
            raise ValueError("bad descriptor")
        seen = 0
        for _ in range(1, pages):
            block = f.read(page)
            tag, rows = struct.unpack_from("<HH", block, 32)
            if len(block) != page or tag != 0x100 or rows != min(capacity, count - seen):
                raise ValueError("bad page")
            for r in range(rows):
                actual = RESULT.unpack_from(block, 40 + r * RESULT.size)
                if actual != want[seen]:
                    raise ValueError((seen, actual, want[seen]))
                seen += 1
        if seen != count or f.read(1):
            raise ValueError("incomplete or trailing output")
    print(json.dumps(dict(rows_verified=seen, rss_kib=rss, plan=p)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, default=Path("zig-out/bin/opensas"))
    parser.add_argument("--rows", type=int, default=30000)
    parser.add_argument("--groups", type=int, default=1999)
    parser.add_argument("--kib", type=int, default=256)
    parser.add_argument("--scale-only", action="store_true")
    args = parser.parse_args()
    cache = Path(".zig-cache")
    cache.mkdir(exist_ok=True)
    if args.rows < 0 or min(args.groups, args.kib) < 1 or not hasattr(os, "wait4"):
        parser.error("requires macOS/Linux, nonnegative rows, positive groups and KiB")
    if shutil.disk_usage(cache).free < args.rows * 512 + 64 * 1024**2:
        parser.error("insufficient free space")
    exe = args.exe.resolve(strict=True)
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        if not args.scale_only:
            compare(Path(tmp), exe)
        scale(Path(tmp), exe, args.rows, args.groups, args.kib)


if __name__ == "__main__":
    main()
