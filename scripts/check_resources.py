"""Admission, SAS cursor semantics and independent resource counts on macOS/Linux."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

from engine_verify import execute, resource_counts


def rejection(exe, root, setup, step, reason, status=1, *, strict=True):
    # Keep both ends open. An accidental read will either consume the
    # sentinel or block waiting for EOF and hit the subprocess timeout.
    data = b"77\n88\n"
    pipe = root / "once"
    rd = os.open(pipe, os.O_RDONLY | os.O_NONBLOCK)
    try:
        wr = os.open(pipe, os.O_WRONLY | os.O_NONBLOCK)
        try:
            os.write(wr, data)
            verify = """
%let post=%sysfunc(open(work.dest));
%put STILL %sysfunc(fetch(&post)) %sysfunc(getvarn(&post,1)) %sysfunc(attrn(&post,nobs));
%put CLOSED %sysfunc(close(&post));
"""
            (root / "job.sas").write_text(setup + "\n" + step + verify)
            result = subprocess.run([exe, "--work-dir", ".", "job.sas"], cwd=root,
                                    env=dict(os.environ, OPENSAS_PLAN="1", OPENSAS_REQUIRE_ENGINE=str(int(strict)),
                                             OPENSAS_RESOURCES="1"), capture_output=True, text=True, timeout=5)
        finally:
            os.close(wr)
        if os.read(rd, 100) != data:
            raise ValueError(f"one-shot input consumed before admission: {step}")
    finally:
        os.close(rd)
    log = result.stderr
    if (result.returncode != status or reason not in log or result.stdout
            or log.count("OPENSAS_WORK member=dest ") != 1 or ("fallback=" in log) == strict
            or "STILL 0 11 3\nCLOSED 0" not in log):
        raise ValueError(f"unexpected refusal for {step}: {log}")
    counts = resource_counts(log)
    if counts["temp_read"] or counts["temp_written"] or counts["work_peak"]:
        raise ValueError(counts)


def check(exe):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        root = Path(tmp)
        os.mkfifo(root / "once")
        (root / "source").write_text("11\n22\n33\n")
        setup = "options memsize=128k; data dest; infile 'source' truncover; input x; run;"
        plain = "data dest; infile 'once' truncover; input x; run;"
        unsupported = plain.replace("truncover", "dsd pad truncover")
        rejection(exe, root, setup, unsupported, "Bounded execution required for DATA (ineligible_step)")
        rejection(exe, root, setup, "options memsize=8k; " + plain, "MEMSIZE=8192 is too small")
        rejection(exe, root, setup, plain.replace("input x;", "array t[2048] _temporary_; input x;"),
                  "MEMSIZE=131072 is too small")
        rejection(exe, root, setup, plain.replace("input x;", "array t[2] _temporary_; input x; t[rand('uniform')]=x;"),
                  "Bounded execution required for DATA (ineligible_step)")
        rejection(exe, root, setup, "filename oszip zip 'once'; data dest; infile oszip; input x; run;",
                  "FILENAME device zip is not supported", 2)
        rejection(exe, root, setup, plain.replace("input x;", "input x; y=;"),
                  "expected an expression", strict=False)
        lock = "\n%let held=%sysfunc(open(work.dest,i));\n"
        for target in ("work.dest", "another dest"):
            attempt = plain.replace("data dest", "data " + target)
            rejection(exe, root, setup + lock, attempt, "in use")
        # Reject a bad secondary target, an invalid output predicate and an
        # unreachable typo before the one-shot source can advance.
        multi = plain.replace("data dest", "data dest second")
        rejection(exe, root, setup, multi.replace("second;", "second(where=(absent>0));"),
                  "Variable absent is not on file")
        rejection(exe, root, setup, multi.replace("run;", "if 0 then output typo;run;"),
                  "not in the list of output data sets")
        rejection(exe, root, setup, multi.replace("second;", "work.dest;"),
                  "Duplicate DATA output")

        # The ordinary interpreter can handle this combination of options.
        fallback = unsupported.replace("once", "source")
        log, _, _ = execute(root, exe, "options memsize=128k;" + fallback +
                            "options memsize=max; data _null_; set dest; put 'ROW ' x; run;")
        if "fallback=ordinary op=data reason=ineligible_step" not in log or "ROW 11\nROW 22\nROW 33" not in log:
            raise ValueError(log)
        resource_counts(log)

        # Values and return codes from SAS OnDemand 9.04.01M9P06052025.
        cursors = """options memsize=max;
data _null_;
 a=open('dest'); b=open('work.dest');
 ra=fetch(a); rb=fetchobs(b,2); xa=getvarn(a,1); xb=getvarn(b,1); pa=curobs(a); pb=curobs(b);
 put 'PAIR ' ra rb xa xb pa pb;
 ra=fetchobs(a,3); rc=fetch(a); p=curobs(a); x=getvarn(a,1); put 'EOF ' rc p x;
 rc=rewind(a); p=curobs(a); x=getvarn(a,1); put 'REW ' rc p x;
 rc=fetch(a); p=curobs(a); x=getvarn(a,1); ca=close(a); twice=close(a); put 'BACK ' rc p x ca twice;
 f=fetch(a); fa=fetchobs(a,1); rw=rewind(a); c=open('dest'); put 'REUSE ' a b c f fa rw; cc=close(c);
 pb=curobs(b); rb=fetch(b); xb=getvarn(b,1); cb=close(b); put 'OTHER ' pb rb xb cb;
run;
"""
        expected = "PAIR 0 0 11 22 1 2\nEOF -1 . .\nREW 0 . .\nBACK 0 1 11 0 70021\nREUSE 1 2 1 70021 70021 70021\nOTHER 2 0 33 0"
        log, _, _ = execute(root, exe, setup + cursors, strict=True)
        if expected not in log:
            raise ValueError(log)
        resource_counts(log)

        # A macro in CALL EXECUTE runs during the DATA step and sees its
        # current ID table. The outer macro reader stays before row one.
        nested = """options memsize=max;
%let held=%sysfunc(open(work.dest,i));
data _null_;
 a=open('dest'); r=fetchobs(a,2);
 call execute('%let result=%sysfunc(fetch(&held));');
 x=getvarn(a,1); put 'LOCAL ' a r x;
run;
%put MAC &result %sysfunc(getvarn(&held,1)) %sysfunc(close(&held));
"""
        log, _, _ = execute(root, exe, setup + nested, strict=True)
        if "LOCAL 1 0 33\nMAC 0 . 0" not in log:
            raise ValueError(log)
        resource_counts(log)

        for rows in (3, 3000):
            (root / "source").write_text("11\n22\n33\n" * (rows // 3))
            for kib in (128, 8192):
                program = setup.replace("128k", f"{kib}k") + """
data dest; set dest; x=x+1; run;
proc sql; create table totals as select sum(x) as s, count(*) as n from dest; quit;
options memsize=max; data _null_; set totals; put 'TOTAL ' s n; run;
"""
                log, _, rss = execute(root, exe, program, strict=True)
                counts = resource_counts(log)
                size = rows * 8 if rows == 3000 and kib == 128 else 0
                if (f"TOTAL {rows * 23} {rows}\n" not in log or "fallback=" in log
                        or log.count("OPENSAS_PLAN scan=") != 3 or rss <= 0
                        or not 0 < counts["operator_peak"] <= kib * 1024 or not counts["metadata_peak"]
                        or any(counts[key] != 2 * size for key in ("temp_read", "temp_written", "work_peak"))):
                    raise ValueError(log)
                print(json.dumps(dict(rows=rows, budget_kib=kib, peak_rss_bytes=rss * 1024, **counts)))
        if {p.name for p in root.iterdir()} != {"source", "once", "job.sas"}:
            raise ValueError("admission left scratch files behind")


if __name__ == "__main__":
    Path(".zig-cache").mkdir(exist_ok=True)
    check(Path("zig-out/bin/opensas").resolve(strict=True))
