"""Check SQL input reuse on tiny SAS and SQLite references, including disk spills."""
import argparse
import os
import random
from pathlib import Path
import subprocess
import tempfile

from engine_queries import Case, RANGE_PERF
from engine_verify import dataset, execute, reference, resource_counts, verify


# Output markers transcribed from SAS OnDemand 9.04.01M9P06052025.
EXPECTED = """C09 JOIN id=1 ta=green tb=blue
C09 JOIN id=1 ta=red tb=blue
C09 JOIN id=2 ta=blue tb=green
C09 JOIN id=2 ta=blue tb=red
C09 JOIN id=3 ta=green tb=
C09 JOIN id=3 ta=red tb=
C09 JOIN id=4 ta=blank tb=
C09 JOIN id=5 ta=red tb=
C09 VIEW id=1 ta=red tb=red
C09 VIEW id=2 ta=blue tb=blue
C09 VIEW id=3 ta=green tb=green
C09 VIEW id=4 ta=blank tb=blank
C09 VIEW id=5 ta=red tb=red
C09 IN id=1
C09 IN id=2
C09 IN id=3
C09 IN id=4
C09 IN id=5
C09 SET k=. tag=blank
C09 SET k=. tag=blank
C09 SET k=1 tag=blue
C09 SET k=1 tag=blue
C09 SET k=2 tag=green
C09 SET k=2 tag=green
C09 SET k=2 tag=red
C09 SET k=2 tag=red
C09 SET k=7 tag=red
C09 SET k=7 tag=red
C09 FILTER id=1
C09 FILTER id=3
C09 FILTER id=5"""

# Each full record is 72 bytes. The empty left side rules out probe I/O.
# UNION ALL must always reread the two logical arms, even on a cache hit.
PIPE = """data empty; id=.; stop; run;
options memsize=128k;
data stable; length id 8 tag $64; infile '/dev/stdin' truncover; input id tag $; run;
"""
PIPE_JOBS = (
    ("joins", """proc sql; create table sink as select l.id, a.tag as ta, b.tag as tb
 from empty l left join stable a on l.id=a.id left join stable b on l.id=b.id;
quit;
%put C09 EMPTY &sqlobs &sqlrc;""", 1, 1),
    ("views", """proc sql; create table sink as select l.id, a.tag as ta, b.tag as tb
 from empty l left join (select id,tag from stable) a on l.id=a.id
 left join (select id,tag from stable) b on l.id=b.id;
quit;
%put C09 EMPTY &sqlobs &sqlrc;""", 2, 2),
    ("union", """proc sql; create table sink as select id,tag from stable union all
 select id,tag from stable; quit;
%put C09 UNION &sqlobs &sqlrc;""", 3, 4),
)


def plans(log):
    return [dict(pair.split("=", 1) for pair in line.split()[1:])
            for line in log.splitlines() if line.startswith("OPENSAS_PLAN ")]


def live_reference(folder, exe):
    program = (Path(__file__).resolve().parents[1] / "tests/fixtures/stream_reuse.sas").read_text()
    for kib in (128, 8192):
        job = program.replace("proc sql;", f"options memsize={kib}k; proc sql;")
        log, _, _ = execute(folder, exe, job, strict=True)
        markers = [line.rstrip() for line in log.splitlines()
                   if line.startswith("C09 ") and not line.startswith("C09 VERSION")]
        reuse = [(int(p.get("reused_projections", 0)), int(p.get("reused_indexes", 0)))
                 for p in plans(log) if p["op"] != "data"]
        if ("fallback=" in log or "ERROR" in log or markers != EXPECTED.splitlines()
                or reuse != [(0, 1), (1, 0), (1, 1), (1, 0), (0, 0)]
                or resource_counts(log)["operator_peak"] > kib * 1024):
            raise ValueError(log[:2500])
    print("31 SAS 9.4 M9 markers and five reuse decisions matched at 128 and 8192 KiB")


def pipe_scans(folder, exe, *, baseline=False):
    record_bytes = 600 * 72
    totals = [0, 0]
    for name, job, reads, writes in PIPE_JOBS:
        (folder / "job.sas").write_text(PIPE + job)
        proc = subprocess.run([exe, "--work-dir", ".", "job.sas"], cwd=folder,
                              env=dict(os.environ, OPENSAS_REQUIRE_ENGINE="1",
                                       OPENSAS_PLAN="1", OPENSAS_RESOURCES="1"),
                              input="1 A\n" * 600, capture_output=True, text=True, timeout=10)
        log = proc.stderr
        counts = resource_counts(log)
        marker = "C09 UNION 1200 0" if name == "union" else "C09 EMPTY 0 0"
        if (proc.returncode or marker not in log or "fallback=" in log or "ERROR" in log
                or (name != "union" and ("reused_work=true" not in log or "index_read=0 " not in log))
                or log.count("scan=infile ") != 1 or counts["operator_peak"] > 128 * 1024):
            raise ValueError(log)
        transfers = [counts["temp_read"], counts["temp_written"]]
        if any(n % record_bytes for n in transfers):
            raise ValueError(counts)
        passes = [n // record_bytes for n in transfers]
        if not baseline and passes != [reads, writes]:
            raise ValueError((name, passes, log))
        totals[0] += passes[0]
        totals[1] += transfers[1]
        print("Previous" if baseline else "Current", name, "WORK passes", passes[0],
              "written bytes", transfers[1])
    return totals


def replacement(folder, exe):
    select = """proc sql; create table chosen as
    select id from stable union all select id from stable; quit;
    data _null_; set chosen; put 'C09 FRESH ' id=; run;"""
    job = "data stable; id=77;run; options memsize=128k;" + select + """
    options memsize=max; data stable; id=42;run; options memsize=128k;
    """ + select.replace("chosen", "again")
    log, _, _ = execute(folder, exe, job, strict=True)
    ids = [line for line in log.splitlines() if line.startswith("C09 FRESH ")]
    if (ids != ["C09 FRESH id=77"] * 2 + ["C09 FRESH id=42"] * 2
            or log.count("reused_projections=1") != 2 or "fallback=" in log):
        raise ValueError(log)
    resource_counts(log)


# One join with repeated right sides, a pair of views, two membership
# probes and a set operation. Both output strings and keys are checked.
MIXED = (
    Case("aliases", """select l.id,a.tag as t1,b.tag as t2 from o.lines l
        left join o.lines a on a.id=l.id left join o.lines b on b.id=l.oid
        order by 1""", (1, 2)),
    Case("views", """select a.id,a.tag as t1,b.tag as t2 from
        (select id,tag from o.lines) a inner join (select id,tag from o.lines) b
        on a.id=b.id order by 1""", (1, 2)),
    Case("membership", """select l.id from o.lines l where l.tag in
        (select tag from o.lines) and l.label2 not in (select tag from o.lines)
        order by 1"""),
    Case("union", """select id,tag from o.lines union all
        select id,tag from o.lines order by 1,2""", (1,)),
)

CONTROLS = (
    Case("different_filters", """select id,tag from o.lines where id<8 union all
        select id,tag from o.lines where id>8 order by 1,2""", (1,)),
    Case("different_positions", """select id as a,oid as b,id as c from o.lines union all
        select id as a,oid as b,oid as c from o.lines order by 1,2,3"""),
    Case("different_bounds", """select l.id,(select count(*) from o.orders a where a.oid<=l.id) as n,
        (select count(*) from o.orders b where b.oid<l.id) as m from o.lines l order by 1"""),
    Case("different_sources", """select oid from o.orders union all
        select id from o.lines order by 1"""),
    Case("different_keys", """select l.id,a.tag as t1,b.tag as t2 from o.lines l
        left join o.lines a on a.id=l.id left join o.lines b on b.oid=l.id
        order by 1,2,3""", (1, 2)),
)


def permutations(exe, seed):
    # Swapping two numeric columns preserves the schema but changes
    # the values. The other half of the pairs should share their bytes.
    rng = random.Random(seed)
    hits = 0
    for rows in (7, 513, 1031):
        with dataset(exe, rows, seed) as (folder, db):
            for i in range(10):
                x, y = rng.sample(["id", "oid", "k", "qty", "price", "tax", "ship", "flag"], 2)
                tag = rng.choice(["tag", "label2"])
                right = f"{x},{y}" if i % 2 else f"{y},{x}"
                case = Case(f"permutation_{i}", f"""select {x},{y},{tag} from o.lines union all
                    select {right},{tag} from o.lines order by 1,2,3""", (2,))
                answer = reference(db, case)
                for kib in (256, 8192):
                    result = verify(folder, exe, case, kib, answer, strict=True)
                    if result["reused_projections"] != i % 2:
                        raise ValueError((seed, rows, kib, case, result))
                    hits += result["reused_projections"]
    print(f"60 SQLite checks with seed {seed}, reused {hits}, separate {60 - hits}")


def check(exe, previous=None):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        folder = Path(tmp)
        live_reference(folder, exe)
        replacement(folder, exe)
        scans = pipe_scans(folder, exe)
        prior = pipe_scans(folder, previous, baseline=True) if previous else None
        if previous and any(x > y for x, y in zip(scans, prior)):
            raise ValueError((scans, prior))
        print("Pipe to WORK, full passes and written bytes", scans, "previous", prior)

    with dataset(exe, 1025, 94) as (folder, db):
        now = old = 0
        for case in MIXED + CONTROLS:
            answer = reference(db, case)
            expected = (int(case in MIXED[1:]), int(case in (MIXED[0], MIXED[2])))
            for kib in (8192, 256):
                result = verify(folder, exe, case, kib, answer, strict=True)
                if (result["reused_projections"], result["reused_indexes"]) != expected:
                    raise ValueError((case.name, result))
            if case in CONTROLS:
                continue
            counts = result["resources"]
            if not 0 < counts["temp_written"] <= 300000:
                raise ValueError(f"unexpected temporary writes for {case.name}")
            now += counts["temp_written"]
            if previous:
                before = verify(folder, previous, case, 256, answer, strict=True)["resources"]
                old += before["temp_written"]
                print(case.name, "previous", before)
            print(case.name, counts)
        if previous and now > old:
            raise ValueError(f"more temporary writes {now} vs {old}")
        print("Mixed temporary bytes written", now, "previous", old if previous else None)

    with dataset(exe, 2050, 94) as (folder, db):
        case = next(c for c in RANGE_PERF if c.name == "partition_sum")
        answer = reference(db, case)
        result = verify(folder, exe, case, 256, answer, strict=True)
        reads = result["resources"]["temp_read"]
        if result["shortcuts"] != 2050 or not 0 < reads <= 5000000:
            raise ValueError(result)
        print("Partitioned running sum", result["resources"])
        if previous:
            print("Previous running sum", verify(folder, previous, case, 256, answer, strict=True)["resources"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path)
    parser.add_argument("--permutations", type=int, metavar="SEED", help="also vary column order")
    args = parser.parse_args()
    cli = Path("zig-out/bin/opensas").resolve()
    check(cli, args.reference.resolve() if args.reference else None)
    if args.permutations is not None:
        permutations(cli, args.permutations)
