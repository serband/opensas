"""Tiny SAS 9.4 references and exact wide-row admission boundaries."""
import os
from pathlib import Path
import struct
import subprocess
import tempfile

from check_replacement import command, contents
from check_resources import rejection
from engine_verify import resource_counts


LONG = ["C08 LONG id=77 n=32767 w=32767 tail=Z b=0",
        "C08 LONG id=42 n=1 w=32767 tail= b=0",
        "C08 LONG id=A n=0 w=32767 tail= b=1"]
MANY = ["C08 MANY c1=A c256=Z id=77 w=128 b=1", "C08 VARS 257 0"]
SETUP = "options memsize=128k; data dest; infile 'small' truncover; input x; run;"


def run(exe, root, job, *, status=0, strict=True):
    kwargs = command(exe, root, job)
    if not strict:
        kwargs["env"].pop("OPENSAS_REQUIRE_ENGINE")
    proc = subprocess.run(**kwargs, timeout=10)
    log = proc.stderr
    if (proc.returncode != status or (strict and "fallback=" in log)
            or (status == 0 and "ERROR" in log)):
        raise ValueError(log[:1500])
    return log, resource_counts(log)


def markers(log):
    # SAS Studio collapses spaces around blank PUT values.
    return [" ".join(line.split()) for line in log.splitlines()
            if line.startswith("C08 ") and not line.startswith("C08 VERSION")]


def reference(exe, root):
    fixture = Path(__file__).resolve().parents[1] / "tests/fixtures/stream_wide.sas"
    valid, invalid = fixture.read_text().split("/* Intentional error. Run last. */")
    for options in ("", "options memsize=192k;"):
        log, counts = run(exe, root, options + valid, strict=False)
        if markers(log) != LONG + MANY:
            raise ValueError(log)
        if options and (counts["operator_peak"] > 192 * 1024 or "storage=disk rows=3 width=32775" not in log):
            raise ValueError(log)
    log, _ = run(exe, root, invalid, strict=False, status=1)
    if "32768" not in log or "32767" not in log:
        raise ValueError(log)

    # Make tiny permanent inputs with the ordinary writer. Require the
    # shared engine for every subsequent step with a configured limit.
    run(exe, root, valid.replace("work.os08", "o.os08"))
    verify_long = valid[valid.index("data _null_"):valid.index("data work.os08many")]
    verify_many = valid[valid.index("data _null_; set work.os08many"):]
    log, counts = run(exe, root, """
options memsize=512k;
data w; set o.os08long; run;
data o.roundtrip; set w; run;
options memsize=max;
%let h=%sysfunc(open(o.roundtrip));
%put C08 ATTR %sysfunc(varlen(&h,1)) %sysfunc(varlabel(&h,1)) %sysfunc(close(&h));
""" + verify_long.replace("work.os08copy", "o.roundtrip"))
    if (markers(log) != ["C08 ATTR 32767 Boundary 0"] + LONG or "scan=work" not in log
            or counts["operator_peak"] > 512 * 1024
            or counts["temp_written"] != 32775 * 3 or counts["temp_read"] != 32775 * 3):
        raise ValueError(log)
    print("Maximum-length native to disk WORK to native", counts)
    log, counts = run(exe, root, """
options memsize=1m;
proc sort data=o.os08many out=o.sorted; by id; run;
proc sql; create table o.q as select c256,id from o.os08many; quit;
options memsize=max;
data _null_; set o.q; put 'C08 SQL ' c256= id=; run;
""" + verify_many.replace("work.os08many", "o.sorted"))
    if (markers(log) != ["C08 SQL c256=Z id=77"] + MANY or "columns=257 op=sort" not in log
            or "columns=2 op=select" not in log or counts["operator_peak"] > 1024 * 1024):
        raise ValueError(log)
    print("257-column SORT and two-column SQL projection", counts)


def wide_sort(exe, root):
    # Force multiple runs with six rows. Require the following DATA step
    # to consume the disk member directly, with the same memory limit.
    run(exe, root, """
data o.many;
  length c1-c256 $128 id 8; c1='A'; c256='Z';
  do id=6 to 1 by -1; output; end;
run;
""")
    log, counts = run(exe, root, """
options memsize=1m;
proc sort data=o.many out=sorted; by id; run;
data _null_; set sorted; put 'C08 SORT ' c1= c256= id=; run;
""")
    size = 6 * (256 * 128 + 8)
    if (markers(log) != [f"C08 SORT c1=A c256=Z id={i}" for i in range(1, 7)]
            or "scan=work columns=257" not in log or "storage=materialized" in log
            or f"spill_write={size} spill_read={size}" not in log
            or counts["operator_peak"] > 1024 * 1024 or counts["temp_written"] != 2 * size):
        raise ValueError(log)
    print("Six-row spilled sort", counts)


def boundaries(exe, root):
    os.mkfifo(root / "once")
    (root / "small").write_text("11\n22\n33\n")

    def program(n, many=False, source="small", kib=64):
        fields = f"c1-c{n} $128" if many else f"s ${n}"
        assign = f"c1='A'; c{n}='Z';" if many else "s='A';"
        return (f"options memsize={kib}k; data dest; length {fields}; "
                f"infile '{source}' truncover; input id; {assign} run;")

    # Equal packed bytes. Only the output name vector should grow.
    name_slice = 2 * struct.calcsize("P")
    _, single = run(exe, root, program(12800))
    _, split = run(exe, root, program(100, many=True))
    if (single["temp_written"] != 3 * 12808 or single["temp_written"] != split["temp_written"]
            or split["operator_peak"] - single["operator_peak"] != 99 * name_slice):
        raise ValueError((single, split))
    print("Equal 12808-byte records with 2 and 101 columns", single["operator_peak"], split["operator_peak"])

    # Derive the per-process fixed allocation from a one-slot buffer.
    # Two more rows must spill without needing even one extra byte.
    (root / "one").write_text("11\n")
    _, base = run(exe, root, program(15000, source="one"))
    last = 15000 + 65536 - base["operator_peak"]
    for many, limit in ((False, last), (True, (last + name_slice) // (128 + name_slice))):
        log, counts = run(exe, root, program(limit, many))
        if (counts["operator_peak"] > 65536 or counts["temp_written"] == 0
                or (not many and counts["operator_peak"] != 65536)):
            raise ValueError(log)
        rejection(exe, root, SETUP, program(limit + 1, many, "once"), "MEMSIZE=65536 is too small")
        run(exe, root, program(limit + 1, many, kib=128))
        print("128-byte columns" if many else "Character bytes", "last", limit, "first refused", limit + 1)

    # An oversized permanent output must preserve every old companion.
    run(exe, root, "data o.dest; label x='Old'; x=77; run;")
    before = contents(root)
    step = program(32767, source="once").replace("data dest;", "data o.dest;")
    rejection(exe, root, "libname o '.'; " + SETUP, step, "MEMSIZE=65536 is too small")
    if contents(root) != before:
        raise ValueError("Failed native admission changed the directory")

    # Actual values can require more evaluation space than their metadata
    # predicts. The first record fits. The second rolls back the whole step.
    (root / "records").write_text("a\n" + "b" * 32766 + "z\n")
    calc = "data dest; length s $32767; infile 'records' truncover; input s $32767.; s=upcase(s); run;"
    log, counts = run(exe, root, SETUP + "options memsize=96k;" + calc + """
%let h=%sysfunc(open(work.dest));
%put C08 ORIGINAL %sysfunc(fetch(&h)) %sysfunc(getvarn(&h,1)) %sysfunc(attrn(&h,nobs)) %sysfunc(close(&h));
""", status=1)
    if ("DATA step iteration 2" not in log or markers(log) != ["C08 ORIGINAL 0 11 3 0"]
            or counts["temp_written"] != 0 or counts["operator_peak"] > 96 * 1024):
        raise ValueError(log)
    log, counts = run(exe, root, "options memsize=192k;" + calc + """
options memsize=max;
data _null_; set dest; n=lengthn(s); last=substr(s,32767,1); put 'C08 RETRY ' n= last=; run;
""")
    if markers(log) != ["C08 RETRY n=1 last=", "C08 RETRY n=32767 last=Z"] or counts["operator_peak"] > 192 * 1024:
        raise ValueError(log)
    print("Second-row failure preserved prior WORK. Retry preserved byte 32767.")


def check(exe):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        root = Path(tmp)
        reference(exe, root)
        wide_sort(exe, root)
        boundaries(exe, root)


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
