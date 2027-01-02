"""Exercise ordered and weighted Summary reports, including forced disk replay."""
import os
import random
from pathlib import Path
import subprocess
import tempfile

from check_settings import run
from engine_verify import resource_counts

PROGRAM = Path("tests/fixtures/stream_ods_report.sas").read_text()
SETUP, JOB = PROGRAM.split("%macro", 1)
JOB = "%macro" + JOB.replace("work.xrw", "o.src")
# SAS Studio 9.04.01M9P06052025, in the PUT order from the fixture.
REFERENCE = """XRZ 1 A 5 3 1 4 10 2.5 1.2247448714 1 7 3 28 2 3 3 3
XRZ 1 B 2 2 0 0 0 . . 0 5 . . . . . .
XRZ 2 C 3 3 0 2 6 3 2 1 5 8 26 1 3 5 5
XRZ 2 D 2 0 0 . . . . . . . . . . . .
XRZ 2 E 3 3 0 0.6 3.9 6.5 1.4747881204 2 9 4.35 29.7 5 7 9 9
XRE 1 A 5 2 1 4 10 2.5 1.7320508076 1 3 3 28 2 3 3 3
XRE 1 B 2 0 0 . . . . . . . . . . . .
XRE 2 C 3 2 0 2 6 3 2.8284271247 1 5 8 26 1 3 5 5
XRE 2 D 2 0 0 . . . . . . . . . . . .
XRE 2 E 3 3 0 0.6 3.9 6.5 1.4747881204 2 9 4.35 29.7 5 7 9 9
XRF 1 A 6 4 1 4 10 2.5 1 1 7 3 28 2 3 3 3
XRF 1 B 2 2 0 0 0 . . 0 5 . . . . . .
XRF 2 C 4 4 0 3 11 3.6666666667 1.8856180832 1 5 10.666666667 51 1 5 5 5
XRF 2 D 2 0 0 . . . . . . . . . . . .
XRF 2 E 3 3 0 0.6 3.9 6.5 1.4747881204 2 9 4.35 29.7 5 7 9 9""".splitlines()


def submit(root, exe, code, budget=128, *, fail=False):
    source = "libname o '.';\n"
    if budget:
        source += f"options memsize={budget}k;\n"
    (root / "job.sas").write_text(source + code)
    env = dict(os.environ, OPENSAS_REQUIRE_ENGINE=str(int(bool(budget))), OPENSAS_PLAN="1", OPENSAS_RESOURCES="1")
    completed = subprocess.run([exe, "--work-dir", ".", "job.sas"], cwd=root, env=env,
                               timeout=20, capture_output=True, text=True)
    log = completed.stderr
    counts = resource_counts(log)
    if (completed.returncode != int(fail) or "fallback=" in log or "declined=strict" in log
            or (budget and counts["operator_peak"] > budget * 1024)):
        raise ValueError(log[:2000])
    return completed.stdout, log, counts


def tagged(log):
    return [" ".join(line.split()) for line in log.splitlines() if line.startswith("XR")]


def reference(root, exe):
    run(root, exe, SETUP.replace("work.xrw", "o.src"))
    plain, log, _ = submit(root, exe, PROGRAM, 0)
    if tagged(log) != REFERENCE or "The MEANS Procedure" not in plain:
        raise ValueError(log)
    for cap in (128, 256):
        listing, log, _ = submit(root, exe, JOB, cap)
        if (listing != plain or tagged(log) != REFERENCE or log.count("group=percentiles") != 3
                or log.count("groups=5 ") != 3):
            raise ValueError(log)
    print("All 15 SAS weighted BY and CLASS rows matched at both limits, including FREQ and EXCLNPWGT")


def compare(root, exe, code):
    plain, _, _ = submit(root, exe, code, 0)
    listing, log, counts = submit(root, exe, code)
    if not plain or plain != listing or "object=Summary" not in log:
        raise ValueError(f"Report differs for {code}\n{log[:1200]}")
    return log, counts


def by_groups(root, exe):
    run(root, exe, """data o.seq; set o.src; rev=3-b; nobs=g; run;
data o.runs;
input b g x;
datalines;
1 7 1
2 . 5
1 7 3
;
run;""")
    # A listing-only request can use a CLASS key named NObs.
    for proc, groups in (
        ("means data=o.src n mean median; by g notsorted; var x;", 8),
        ("means data=o.seq n mean std p1 qrange vardef=wgt; by descending rev; class nobs; var x; weight w;", 5),
        ("means data=o.src mean min n std stderr t prt maxdec=3; by b; class g; var x; weight w; freq f;", 5),
        ("summary data=o.src print nonobs p25 p50 p75; by b; class g; var x;", 5),
        ("means data=o.runs n mean; by b notsorted; class g; var x;", 1),
        ("means data=o.runs missing n mean; by b notsorted; class g; var x;", 3),
    ):
        log, _ = compare(root, exe, "proc " + proc + "run;")
        if "op=report" not in log or f"groups={groups} " not in log:
            raise ValueError(log)
    report = """ods select Means.ByGroup2.Summary;
ods output Summary=want;
proc means data=o.src mean; by b; class g; var x; run;
data _null_; set want; put 'XR ' b g; run;"""
    log, _ = compare(root, exe, report)
    if tagged(log) != ["XR 1 A", "XR 1 B", "XR 2 C", "XR 2 D", "XR 2 E"]:
        raise ValueError(log)
    run(root, exe, "data o.safe; sentinel=88; run;")
    saved = (root / "safe.sas7bdat").read_bytes()
    for source, order in (("src", "descending "), ("runs", "")):
        bad = f"ods output Summary=o.safe; proc means data=o.{source} median; by {order}b; class g; var x; run;"
        listing, log, _ = submit(root, exe, bad, fail=True)
        if listing or "is not sorted" not in log or (root / "safe.sas7bdat").read_bytes() != saved:
            raise ValueError(log)
    print("BY order, repeated runs, filtered pages and failure before replacement passed")


def combinations(root, exe, seed):
    rng = random.Random(seed)
    columns = [("A", "C", "Z", "."), (".", 1, 2, 3), (".", -5, 0, 1, 7, 11),
               (".", 2, 3, 5, 12, 105), (".", -3, 0, 0.1, 0.2, 0.3, 1, 2, 4), (".", 0, 1, 1, 1, 2.8)]
    rows = [str(i // 60 + 1) + " " + " ".join(str(rng.choice(c)) for c in columns) for i in range(180)]
    run(root, exe, "data o.gen; length g $2; input b g $ k x y w f; datalines;\n"
        + "\n".join(rows) + "\n;run;")
    options = [("missing", ""), ("nonobs", ""), ("exclnpwgt", ""),
               ("vardef=df", "vardef=n", "vardef=weight", "vardef=wdf"),
               ("median q1 q3 qrange p95", "std mean min max", "css uss sumwgt sum",
                "p1 p5 p10 p40 p50 p95 p99", "mean std median qrange")]
    roles = [("by b;", ""), ("class g k;", "class k;", "class g;", ""), ("weight w;", ""), ("freq f;", "")]
    for _ in range(24):
        config = " ".join(rng.choice(c) for c in options)
        statements = "".join(rng.choice(c) for c in roles)
        compare(root, exe, f"""options ls=80 nocenter; ods output Summary=out;
proc means data=o.gen maxdec=4 n nmiss {config}; {statements} var x y; run;""")
    print(f"24 generated Summary reports matched ordinary execution with seed {seed}")


def frequencies(root, exe):
    run(root, exe, "data o.tworows; input x f; datalines;\n1 1000000\n5 1000000\n;run;")
    _, log, counts = submit(root, exe, """ods output Summary=tab;
proc means data=o.tworows n median p25 p75; var x; freq f; run;
data _null_; set tab; put 'XR ' x_n x_median x_p25 x_p75; run;""")
    if (tagged(log) != ["XR 2000000 3 1 5"] or "rows=2 selected=2" not in log or counts["temp_written"]):
        raise ValueError(log)


def spill(root, exe):
    run(root, exe, """data o.many;
length g $2;
do id=1 to 2200;
  b=1+int((id-1)/1100); g=ifc(mod(id,2)=0,'A','B'); k=1+mod(id-1,550);
  x=mod(id,71); y=mod(id,29); w=1+mod(id,5); f=1+mod(id,2); output;
end;
run;""")
    header = "options ls=80 nocenter; title 'testing'; footnote 'end';"
    for stats, freq, strategy in (("n sum mean p25 median p95", "", "percentiles"),
                                  ("n sum mean std", "freq f;", "sorted")):
        code = f"""ods output Summary=out;
proc means data=o.many {stats}; by b; class g k; var x y; weight w; {freq} run;"""
        log, counts = compare(root, exe, header + code)
        if (f"group={strategy}" not in log or "groups=1100 " not in log or "spill_write=0 " in log
                or "storage=disk rows=1100" not in log or not counts["temp_read"] or not counts["temp_written"]):
            raise ValueError(log)
        print(f"1,100 visible groups with {strategy} replay at 128 KiB, operator peak {counts['operator_peak']} bytes")
        if strategy == "percentiles":
            native, nlog, _ = submit(root, exe, header + code.replace("Summary=out", "Summary=o.big"))
            plain, _, _ = submit(root, exe, header + code, 0)
            _, log, _ = submit(root, exe, """data _null_; set o.big;
if _n_=1 or _n_=1100 then put 'XR ' b g k NObs x_median y_median; run;""")
            if (native != plain or "sink=native" not in nlog or "rows=1100 " not in log
                    or tagged(log) != ["XR 1 A 2 2 28.5 1.5", "XR 2 B 549 2 42.5 24.5"]):
                raise ValueError(nlog + log)
    # One distribution exceeds its private pair buffer. A second, shorter
    # distribution must read only its own values on reuse.
    compare(root, exe, "proc summary data=o.many print q1 median q3 p90 p99; by b; var id y; run;")
    log, _ = compare(root, exe, """ods output Summary=per;
proc means data=o.many n p1 p5 p10 p20 p25 p30 p40 p50 p60 p70 p75 p80 p90 p95 p99; var id; run;
data _null_; set per; put 'XR ' id_n id_p1 id_p25 id_p50 id_p75 id_p99; run;""")
    if tagged(log) != ["XR 2200 22.5 550.5 1100.5 1650.5 2178.5"] or "spill_write=0 " in log:
        raise ValueError(log)


def check(exe, seed=3313):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        root = Path(tmp)
        reference(root, exe)
        by_groups(root, exe)
        frequencies(root, exe)
        combinations(root, exe, seed)
        spill(root, exe)


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
