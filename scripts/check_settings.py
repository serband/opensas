"""Check session settings on tiny SAS 9.4 M9 examples and generated windows."""
import os
from pathlib import Path
import random
import subprocess
import tempfile

from check_resources import rejection
from engine_verify import resource_counts


PROGRAM = Path("tests/fixtures/stream_settings.sas").read_text()
SETUP, JOB = PROGRAM.split("options firstobs=2 obs=4;", 1)
JOB = "options firstobs=2 obs=4;" + JOB
LIMIT = "options memsize=256k;\n"
INPUT = "libname o '.';\n"
# Each value is an observed ID in encounter order, including the descending sorts.
IDS = {"set": "357", "if": "3", "loc": "135", "ord": "432", "flt": "753",
       "all": "234", "sql": "357", "opt": "135", "a": "753", "b": "35",
       "c": "57", "d": "579", "e": "63"}


def run(root, exe, program, *, strict=False, refusal=None, kib=256, status=0):
    (root / "job.sas").write_text(INPUT + program)
    env = dict(os.environ, OPENSAS_PLAN="1", OPENSAS_REQUIRE_ENGINE=str(int(strict)), OPENSAS_RESOURCES="1")
    result = subprocess.run([exe, "--work-dir", ".", "job.sas"], cwd=root, capture_output=True,
                            text=True, timeout=15, env=env)
    log = result.stderr
    stats = resource_counts(log)
    if stats["operator_peak"] > kib * 1024 or result.returncode != (1 if refusal else status):
        raise ValueError(log)
    if strict and "fallback=" in log:
        raise ValueError(log)
    if refusal:
        if (f"declined=strict op={refusal[0]} reason={refusal[1]}\n" not in log
                or f"({refusal[1]})" not in log or result.stdout or "OPENSAS_PLAN scan=" in log
                or stats["temp_written"] or stats["temp_read"] or stats["work_peak"]):
            raise ValueError(log)
    markers = [s for s in log.splitlines() if s.startswith("C11 ")]
    return markers, result.stdout.split(), log


def reference(root, exe):
    run(root, exe, SETUP.replace("work.os11src", "o.src")
        + "data o.dest; id=77; run; data o.other; set o.src; run;")
    native = JOB.replace("work.os11src", "o.src")
    # The statement WHERE on SORT and the dataset WHERE on SQL use the
    # interpreter. Exercise those in both ordinary and permissive runs.
    strict_job = "\n".join(line for line in native.splitlines() if not any(
        s in line for s in ("os11flt", "%rows(flt)", "os11d ", "%rows(d)")))
    # Ordinary loading pins a permanent input for the session. Give
    # both fallback cases a separate copy so later scans still stream.
    native = "\n".join(line.replace("o.src", "o.other") if ("os11flt" in line or "os11d " in line)
                       else line for line in native.splitlines())
    for program, strict in ((PROGRAM, False), (LIMIT + native, False), (LIMIT + strict_job, True)):
        expected = []
        for name, values in IDS.items():
            if name == "a":
                expected.extend(["C11 SUM g=0 total=6", "C11 SUM g=1 total=3"])
            if not strict or name not in ("flt", "d"):
                expected.extend(f"C11 {name} id={i}" for i in values)
        expected.append("C11 ZERO 1 1 1")
        markers, listing, log = run(root, exe, program, strict=strict)
        if markers != expected or listing != ["visible", "-------", "45"]:
            raise ValueError(log)
        if program.startswith(LIMIT):
            if (log.count("op=sort sink=work") != 2 or "filter=present group=" not in log
                    or "op=select filter=where" not in log or "op=data eval=ordered" not in log
                    or log.count("fallback=") != (0 if strict else 2)):
                raise ValueError(log)
            if not strict and ("reason=sort_where" not in log or "reason=sql_input_options" not in log):
                raise ValueError(log)
    print("SAS 9.4 M9 row order, partial overrides, zero-row results and restored listing matched")


def controls(root, exe):
    (root / "records").write_text("".join(f"{i}\n" for i in range(1, 10)))
    job = """options firstobs=2 obs=4;
data _null_; infile 'records' firstobs=1 truncover; input id; put 'C11 RAW ' id=; run;
data _null_; infile 'records' obs=3 truncover; input id; put 'C11 RAWB ' id=; run;
data _null_; set o.src end=last nobs=n; where g=1; put 'C11 INFO ' id= _n_= n= last=; run;
proc sort data=o.src(firstobs=1 obs=3) out=s; by descending id; run;
proc summary data=o.src(obs=3) nway; class g; var id; output out=r sum=total; run;
proc means data=o.src nway noprint; class g; var id; output out=m sum=total; run;
proc sql;
 create table a as select g, sum(id) as total from o.src where id>2
  group by g having sum(id)>5 order by g;
 create table b as select distinct g from o.src where id>2 order by g;
quit;
options firstobs=1 obs=max;
data _null_; set m; put 'C11 MEANS ' g= total=; run;
data _null_; set a; put 'C11 HAVING ' g= total=; run;
data _null_; set b; put 'C11 DISTINCT ' g=; run;
data _null_; set s; put 'C11 SORT ' id=; run;
data _null_; set r; put 'C11 SUB ' g= total=; run;
"""
    expected = ([f"C11 RAW id={i}" for i in (1, 2, 3, 4)] + [f"C11 RAWB id={i}" for i in (2, 3)]
                + [f"C11 INFO id={i} _N_={n} n=9 last={int(n == 3)}" for n, i in enumerate((3, 5, 7), 1)]
                + ["C11 MEANS g=0 total=6", "C11 MEANS g=1 total=3", "C11 HAVING g=0 total=10",
                   "C11 DISTINCT g=0", "C11 DISTINCT g=1"]
                + [f"C11 SORT id={i}" for i in (3, 2, 1)] + ["C11 SUB g=0 total=2", "C11 SUB g=1 total=3"])
    for limit in ("", LIMIT):
        markers, _, log = run(root, exe, limit + job, strict=bool(limit))
        if markers != expected:
            raise ValueError(log)
    print("INFILE, NOBS, END, SORT, SUMMARY, MEANS, HAVING and DISTINCT use the expected input limits")


def ods(root, exe):
    # Nonlisting procedures must retire a one-use list. A persistent
    # list and EXCLUDE ALL must survive until explicitly changed.
    job = """ods select OneWayFreqs;
proc sort data=o.src out=s; by id; run;
proc sql; select sum(id) as after_sort from s; quit;
ods select OneWayFreqs;
proc summary data=s nway; class g; var id; output out=r sum=total; run;
proc sql; select sum(total) as after_group from r; quit;
ods select OneWayFreqs;
proc sql; create table t as select id from s; quit;
proc sql; select sum(id) as after_create from t; quit;
ods select OneWayFreqs(persist);
proc sql; select id as hidden from t; quit;
proc sql; select id as hidden_again from t; quit;
ods select all;
proc sql; select sum(id) as restored from t; quit;
"""
    ordinary = run(root, exe, job)[1]
    _, listing, log = run(root, exe, LIMIT + job, strict=True)
    if (listing != ordinary or listing[::3] != ["after_sort", "after_group", "after_create", "restored"]
            or listing[2::3] != ["45"] * 4):
        raise ValueError((listing, log))
    capture = """options firstobs=2 obs=4;
proc sql; create table j as select a.id from o.src a inner join o.src b on a.id=b.id where a.g=1; quit;
options firstobs=1 obs=max;
data _null_; set j; put 'C11 JOIN ' id=;run;
ods exclude all;
ods output OneWayFreqs=cap;
proc freq data=o.src; tables g; run;
ods output close;
ods exclude none;
data _null_; set cap; put 'C11 FREQ ' g= frequency=;run;
"""
    markers, listing, log = run(root, exe, LIMIT + capture)
    if (listing or markers != ["C11 JOIN id=3", "C11 FREQ g=0 Frequency=4", "C11 FREQ g=1 Frequency=5"]
            or log.count("reason=ods_output") != 1 or log.count("reason=observation_limits_join") != 1):
        raise ValueError(log)
    recovery = """options nosyntaxcheck;
ods select OneWayFreqs;
ods output OneWayFreqs=f;
data pass; set o.src; run;
proc sql; create table held as select id from pass; quit;
proc sql; select sum(id) as restored from pass; quit;
"""
    _, listing, log = run(root, exe, LIMIT + recovery, strict=True, status=1)
    if (listing != ["restored", "--------", "45"] or log.count("declined=strict op=sql reason=ods_output") != 1
            or log.count("OPENSAS_PLAN scan=") != 2 or "member=held " in log):
        raise ValueError(log)
    print("One-use and persistent ODS lists, suppressed output, FREQ capture and join fallback matched")


def batches(root, exe):
    # The same 17,600 bytes of observations spill at 128 KiB and stay
    # resident at 512 KiB. The odd IDs cross the 1,024-row batch boundary.
    run(root, exe, "data o.longer; do id=1 to 1100; g=mod(id,2); output; end; run;")
    for kib in (128, 512):
        source = "stage" if kib == 128 else "o.longer"
        job = f"""options memsize={kib}k;
data stage; set o.longer; run;
options firstobs=513 obs=515;
data _null_; set stage end=done; where g=1; put 'C11 SET ' id= done=; run;
proc sql; create table q as select id from stage where g=1 order by id desc; quit;
options firstobs=1024 obs=1026;
proc sort data={source} out=s; by descending id; run;
proc summary data=stage nway; class g; var id; output out=r sum=total; run;
options firstobs=1 obs=max;
data _null_; set q; put 'C11 SQL ' id=; run;
data _null_; set s; put 'C11 SORT ' id=; run;
data _null_; set r; put 'C11 GROUP ' g= total=; run;
options obs=0;
data empty; set stage; run;
proc sql; create table emptyq as select id from stage; quit;
proc sort data={source} out=emptys; by id; run;
"""
        expected = ([f"C11 SET id={i} done={int(i == 1029)}" for i in (1025, 1027, 1029)]
                    + [f"C11 SQL id={i}" for i in (1029, 1027, 1025)]
                    + [f"C11 SORT id={i}" for i in (1026, 1025, 1024)]
                    + ["C11 GROUP g=0 total=2050", "C11 GROUP g=1 total=1025"])
        markers, _, log = run(root, exe, job, strict=True, kib=kib)
        storage = "disk" if kib == 128 else "memory"
        plans = [line for line in log.splitlines() if line.startswith("OPENSAS_PLAN ")]
        if (markers != expected or f"member=stage storage={storage} rows=1100 " not in log
                or len(plans) != 11 or "rows=1029 selected=3 " not in plans[1]
                or "rows=1026 selected=3 " not in plans[4]
                or not all("batches=0 output=0 " in line for line in plans[-3:])):
            raise ValueError(log)
        print(f"{kib} KiB {storage} WORK crossed batches, stopped at observation limits and read zero batches for OBS=0")

    # A full grouping hash table forces the WHERE pipeline to rewind.
    replay = """options memsize=128k firstobs=17 obs=500;
proc sql; create table sums as select id, sum(id) as total from o.longer
  where mod(id,2)=1 group by id; quit;
options firstobs=1 obs=max;
proc sql; select count(*) as n, sum(total) as s from sums; quit;
"""
    _, listing, log = run(root, exe, replay, strict=True, kib=128)
    grouped = next(line for line in log.splitlines() if "group=sorted " in line)
    if "replayed=0 " in grouped or listing[-2:] != ["484", str(sum(range(33, 1000, 2)))]:
        raise ValueError(log)
    print("SQL hash replay preserved all 484 groups and the sum of 249744")


def refusals(root, exe):
    sort = "proc sort data=o.src out=o.dest; by id; run;"
    create = "proc sql; create table o.dest as select id from o.src; quit;"
    cases = [
        ("sort", "ods_output", "ods output OneWayFreqs=f; " + sort),
        ("sort", "ods_trace", "ods trace on; " + sort),
        ("sort", "sort_where", "options obs=2; " + sort.replace("by id", "where g=1; by id")),
        ("sort", "firstobs_max", "options firstobs=max; " + sort),
        ("data", "firstobs_max", "data o.dest; set o.src(firstobs=max); run;"),
        ("sql", "firstobs_max", "options firstobs=max; " + create),
        ("sql", "ods_output", "ods output OneWayFreqs=f; " + create),
        ("sql", "ods_filtered_statements", "ods exclude all; " + create.replace("quit;", "select id from o.src; quit;")),
        ("sql", "observation_limits_join", "options obs=3; proc sql; create table o.dest as select a.id from o.src a inner join o.src b on a.id=b.id; quit;"),
        ("sql", "observation_limits_subquery", "options firstobs=2; " + create.replace("o.src;", "o.src where id in (select id from o.src);")),
        ("sql", "observation_limits_set", "options obs=3; " + create.replace("o.src;", "o.src union select id from o.src;")),
        ("summary", "summary_where", "options obs=3; proc summary data=o.src nway; where g=1; class g; var id; output out=o.dest sum=total; run;"),
    ]

    def snapshot():
        return {p.name: p.read_bytes() for p in root.iterdir() if p.name != "job.sas"}

    before = snapshot()
    for op, reason, job in cases:
        run(root, exe, LIMIT + job, strict=True, refusal=(op, reason))
        if before != snapshot():
            raise ValueError(f"{reason} changed a permanent file")
    os.mkfifo(root / "once")
    (root / "source").write_text("11\n22\n33\n")
    setup = LIMIT + "data dest; infile 'source' truncover; input x; run;"
    rejection(exe, root, setup, "options firstobs=max; data dest; infile 'once' truncover; input x; run;",
              "Bounded execution required for DATA (firstobs_max)")
    print(f"{len(cases)} named strict refusals preserved permanent files. One refused pipe remained unread")


def windows(root, exe, seed):
    rng = random.Random(seed)
    statements, expected = [], []
    for i in range(24):
        first, last, mod = rng.randint(1, 7), rng.randint(0, 9), rng.randint(2, 5)
        ids = [x for x in range(1, 10) if x % mod != 0][first - 1:last]
        statements.append(f"""options firstobs={first} obs={last};
data _null_; set o.src; where mod(id,{mod}) ne 0; put 'C11 SET{i} ' id=; run;
proc sql; create table t{i} as select id from o.src where mod(id,{mod}) ne 0 order by id desc; quit;
options firstobs=1 obs=max;
data _null_; set t{i}; put 'C11 SQL{i} ' id=; run;""")
        expected.extend(f"C11 SET{i} id={x}" for x in ids)
        expected.extend(f"C11 SQL{i} id={x}" for x in reversed(ids))
    for limit in ("", LIMIT):
        markers, _, log = run(root, exe, limit + "\n".join(statements), strict=bool(limit))
        if markers != expected or (limit and log.count("OPENSAS_PLAN scan=") != 72):
            raise ValueError(log[:2000])
    print(f"24 generated observation ranges matched independent SET and ordered SQL results, seed={seed}")


def check(exe, seed=3311):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        root = Path(tmp)
        reference(root, exe)
        controls(root, exe)
        ods(root, exe)
        windows(root, exe, seed)
        batches(root, exe)
        refusals(root, exe)


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
