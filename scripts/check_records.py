"""Held INPUT records and record pointers against SAS 9.4 M9 and a Python oracle."""
from pathlib import Path
import os
import random
import select
import signal
import subprocess
import sys
import tempfile
import time

from check_replacement import command, contents, fifo_writer
from check_resources import rejection
from check_settings import run
from engine_verify import resource_counts


PROGRAM = Path("tests/fixtures/stream_records.sas").read_text()
LIMIT = "options memsize=256k;\n"
GENERATED_LIMITS = ("", LIMIT, "options memsize=1m;\n")
# SAS OnDemand 9.04.01M9P06052025. Negative jobs are checked separately.
EXPECTED = """D07 A 1 1 0 0
D07 A 2 5 0 0
D07 A 3 7 0 0
D07 A 4 11 0 0
D07 A 5 12 1 0
D07 B 1 1 2 3 0 0
D07 B 2 5 6 . 0 0
D07 B 3 7 8 9 0 0
D07 B 4 11 . . 0 0
D07 B 5 12 13 14 1 0
D07 C 1 1 2 0 0
D07 C 2 3 4 0 0
D07 C 3 . . 0 0
D07 C 4 . . 0 0
D07 C 5 . . 0 0
D07 C 6 . . 0 0
D07 C 7 . . 0 0
D07 C 8 . . 0 0
D07 C 9 . . 0 0
D07 C 10 . . 0 0
D07 F 1 1 2 0 0
D07 F 2 3 4 0 0
D07 F 3 5 6 0 0
D07 F 4 7 8 0 0
D07 F 5 9 10 0 0
D07 F 6 11 12 1 0
D07 F 7 13 14 1 0
D07 S 1 1 5 0 0
D07 S 2 7 11 0 0
D07 H 1 1 5 1 0 0
D07 H 2 7 11 7 0 0
D07 R 1 5 1 5 0 0
D07 R 2 11 7 11 0 0
D07 P 1 2 1 0 0
D07 P 2 6 5 0 0
D07 P 3 8 7 0 0
D07 P 4 . 11 0 0
D07 P 5 13 12 1 0
D07 T 1 1 7 0 0
D07 E 1 11 33 0 8 33 44 55
D07 E 2 66 88 1 8 88 99 00
D07 K 1 11 33 0 5 11 22
D07 K 2 66 88 1 5 66 77
D07 W 1 11 22 0
D07 W 2 33 44 0
D07 W 3 55 66 0
D07 W 4 77 88 1
D07 W 5 99 0 1
D07 Q 1 11 22 0
D07 Q 2 . . 0
D07 Q 3 33 44 0
D07 Q 4 55 . 0
D07 Q 5 . . 0
D07 D 1 a b,c 0
D07 D 2 d e 0
D07 D 3 f g 0
D07 D 4 h i 0
D07 D 5 j k 0
D07 D 6 l m 1
D07 J 1 a b,c f g 0
D07 J 2 h i l m 1
D07 V 1 a b,c 0
D07 V 2 f g 0
D07 V 3 h i 0
D07 V 4 l m 1
D07 Y 1 1 5 1 2 0
D07 Y 2 7 9 7 8 1
D07 X 1 2 0
D07 X 2 6 0
D07 X 3 8 0
D07 X 4 10 1
D07 G 1 1 2 0
D07 G 2 3 4 0
D07 G 3 5 6 0
D07 G 4 7 8 0
D07 G 5 9 10 1""".splitlines()
BUF = 16 * 1024


def markers(log):
    return [s for s in log.splitlines() if s.startswith("D07 ")]


def samples(root):
    (root / "d7one.txt").write_text("1 2 3 4\n5 6\n7 8 9 10\n11\n12 13 14 15\n")
    (root / "d7two.txt").write_text("11 22\n33 44 55\n66 77\n88 99 00\n")
    (root / "d7csv.txt").write_text('a,"b,c",d,e\nf,g\nh,i,j,k\nl,m\n')
    (root / "d7four.txt").write_text("1 2 3 4\n5 6\n7 8\n9 10\n")


def reference(root, exe):
    samples(root)
    for program, strict in ((PROGRAM, False), (LIMIT + PROGRAM, True)):
        _, _, log = run(root, exe, program, strict=strict, kib=256)
        if markers(log) != EXPECTED:
            raise ValueError((markers(log), log[-900:]))
        if strict and ("scan=infile " not in log or "fallback=" in log or "declined=" in log):
            raise ValueError(log[:1600])

    for job, message in (
        ("""data _null_; infile 'd7two.txt' missover end=e;
if _n_>4 then stop; input a b @@; put 'D07 M ' a b; run;""", "MISSOVER"),
        ("""data _null_; infile 'd7four.txt' truncover end=e;
if _n_>6 then stop; input x / y #1 z; put 'D07 BAD ' x y z; run;""", "Old line"),
    ):
        for limit in ("", LIMIT):
            _, _, log = run(root, exe, limit + job, strict=bool(limit), status=1)
            if message not in log or any(s.startswith("D07 ") for s in log.splitlines()):
                raise ValueError(log)


def stall(root, exe):
    (root / "one.txt").write_text("1 2 3 4\n5 6\n7 8 9 10\n11\n12 13 14 15\n")
    (root / "empty.txt").write_text("")
    unguarded = """data _null_;
infile 'one.txt' truncover;
input a b @@;
put 'D07 S ' a b; run;"""
    guarded = """data _null_;
infile 'one.txt' truncover;
if _n_>4 then stop;
input a b @@;
put 'D07 G ' _n_ a b; run;"""
    release = """data _null_;
infile 'one.txt' truncover;
if _n_>5 then stop;
input a b @@;
if missing(a) then input;
put 'D07 Q ' _n_ a b; run;"""
    skipped = """data _null_;
infile 'one.txt' truncover;
if 0 then do; if _n_>10 then stop; end;
input a b @@;
put 'D07 K ' a b; run;"""
    empty = """data _null_;
infile 'empty.txt' truncover;
if _n_>3 then stop;
input a b @@;
put 'D07 E ' a b; run;"""
    for limit in ("", LIMIT):
        _, _, log = run(root, exe, limit + unguarded, strict=bool(limit), status=1)
        if "did not advance the held record" not in log or "D07 S 1 2" not in log:
            raise ValueError(log)
        if limit:
            _, _, log = run(root, exe, limit + skipped, strict=True, refusal=("data", "ineligible_step"))
        else:
            _, _, log = run(root, exe, skipped, status=1)
            if "did not advance the held record" not in log:
                raise ValueError(log)
        _, _, log = run(root, exe, limit + guarded, strict=bool(limit))
        if [s for s in log.splitlines() if s.startswith("D07 G ")] != [
                "D07 G 1 1 2", "D07 G 2 3 4", "D07 G 3 . .", "D07 G 4 . ."]:
            raise ValueError(log)
        _, _, log = run(root, exe, limit + release, strict=bool(limit))
        if [s for s in log.splitlines() if s.startswith("D07 Q ")] != [
                "D07 Q 1 1 2", "D07 Q 2 3 4", "D07 Q 3 . .", "D07 Q 4 5 6", "D07 Q 5 . ."]:
            raise ValueError(log)
        _, _, log = run(root, exe, limit + empty, strict=bool(limit))
        if any(s.startswith("D07 E ") for s in log.splitlines()):
            raise ValueError(log)


def stop_guards(root, exe):
    # M9 produced the same four rows for EQ, reversed LT, GT and GE.
    # Exercise each guard on its own so a second guard cannot mask a bug.
    (root / "held.txt").write_text("1 2\n3 4\n")
    source = "data _null_; infile 'held.txt' truncover;\n"
    read = "input a b @@; "
    emit = "put 'D07 STOP ' _n_ a b; run;"
    expected = ["D07 STOP 1 1 2", "D07 STOP 2 . .", "D07 STOP 3 . .", "D07 STOP 4 . ."]
    for limit in ("", LIMIT):
        for cond in ("_n_=5", "4<_n_", "_n_>4", "_n_>=5", "5=_n_", "5<=_n_"):
            guard = f"if {cond} then stop; "
            for body in (guard + read, read + guard):
                _, _, log = run(root, exe, limit + source + body + emit, strict=bool(limit))
                if markers(log) != expected:
                    raise ValueError((body, log[-500:]))

        # Keep an independent tripwire for a broken implementation. It must
        # never execute. No unbounded output even if the guard regresses.
        tripwire = "if _n_=10 then do; put 'D07 TOO LATE'; stop; end; "
        for skip in ("if missing(a) then delete;", "if missing(a) then return;", "if a;"):
            guard = "if _n_>4 then stop; "
            reached = limit + source + read + tripwire + guard + skip + emit
            _, _, log = run(root, exe, reached, strict=bool(limit))
            if markers(log) != expected[:1]:
                raise ValueError((skip, log[-500:]))
            skipped = limit + source + read + tripwire + skip + guard + "run;"
            _, _, log = run(root, exe, skipped, strict=bool(limit), status=1)
            if "did not advance the held record" not in log or markers(log):
                raise ValueError((skip, log[-500:]))

        # The first iteration skips the equality. From iteration two onward
        # it is evaluated, but the only iteration it could stop has passed.
        for body in ("if _n_=1 then delete; if _n_=1 then stop;",
                     "if _n_=4.5 then stop;"):
            job = limit + source + read + tripwire + body + "run;"
            _, _, log = run(root, exe, job, strict=bool(limit), status=1)
            if "did not advance the held record" not in log or markers(log):
                raise ValueError((body, log[-500:]))


def boundary(root, exe):
    for off in (BUF - 1, BUF, BUF + 1):
        (root / "split.txt").write_bytes(b"A" * (off - 2) + b" 42\nB 7\n")
        job = """data _null_;
infile 'split.txt' truncover lrecl=32767;
input x $ y; put 'D07 W ' y; run;"""
        for limit, kib in (("", 0), (LIMIT, 256), ("options memsize=1m;\n", 1024)):
            _, _, log = run(root, exe, limit + job, strict=bool(limit), kib=kib or 256)
            if [s for s in log.splitlines() if s.startswith("D07 W ")] != ["D07 W 42", "D07 W 7"]:
                raise ValueError((off, log[-400:]))
        (root / "csv.txt").write_bytes(b"a" * (off - 1) + b',"b,c",d\n')
        job = """data _null_;
infile 'csv.txt' dsd truncover lrecl=32767;
length x y z $32767;
input x $ y $ z $; put 'D07 C ' z; run;"""
        _, _, log = run(root, exe, "options memsize=1m;\n" + job, strict=True, kib=1024)
        if [s for s in log.splitlines() if s.startswith("D07 C ")] != ["D07 C d"]:
            raise ValueError((off, log[-400:]))

    for nl, width in ((b"\n", 16383), (b"\r\n", 16382)):
        (root / "nl.txt").write_bytes(b"Z" * (BUF - len(nl)) + nl + b"tail 9\n")
        job = """data _null_;
infile 'nl.txt' truncover lrecl=32767 length=len end=e;
input; put 'D07 N ' _n_ len e; run;"""
        _, _, log = run(root, exe, LIMIT + job, strict=True)
        if [s for s in log.splitlines() if s.startswith("D07 N ")] != [
                f"D07 N 1 {width} 0", "D07 N 2 6 1"]:
            raise ValueError(log)

    (root / "odd.txt").write_bytes(b"  1 2\n\n3,\n4 5")
    job = """data _null_;
infile 'odd.txt' dsd truncover lrecl=80 end=e;
input x y; put 'D07 O ' _n_ x y e; run;"""
    rows = None
    for limit in ("", LIMIT):
        _, _, log = run(root, exe, limit + job, strict=bool(limit))
        got = [s for s in log.splitlines() if s.startswith("D07 O ")]
        if rows is None:
            rows = got
        elif got != rows:
            raise ValueError((rows, got, log[-400:]))

    (root / "win.txt").write_text("1\n2\n3\n4\n5\n")
    job = """data _null_;
infile 'win.txt' firstobs=2 obs=4 end=e;
input x; put 'D07 F ' x e; run;"""
    _, _, log = run(root, exe, LIMIT + job, strict=True)
    if [s for s in log.splitlines() if s.startswith("D07 F ")] != [
            "D07 F 2 0", "D07 F 3 0", "D07 F 4 1"]:
        raise ValueError(log)


def ownership(root, exe):
    (root / "own.txt").write_text("alpha\nbravo\ncharlie\ndelta\necho\nfoxtrot\n")
    jobs = [
        ("""data _null_;
infile 'own.txt' truncover lrecl=16;
length first $16;
input first $ / / /;
put 'D07 B ' first; run;""", ["D07 B alpha"]),
        ("""data _null_;
infile 'own.txt' truncover lrecl=16;
if _n_>2 then stop;
input #3 c $ #1 a $ @;
input more $;
put 'D07 H ' _n_ a c more; run;""", ["D07 H 1 alpha charlie  ", "D07 H 2 delta foxtrot  "]),
        ("""data _null_;
infile 'own.txt' truncover lrecl=16;
retain p 3;
array t[2] $1;
input @p t[1] $1. @1 t[2] $1.;
put 'D07 P ' t[1] t[2]; run;""", ["D07 P p a", "D07 P a b", "D07 P a c",
                                 "D07 P l d", "D07 P h e", "D07 P x f"]),
    ]
    (root / "q.txt").write_text('"a""b",c\n')
    jobs.append(("""data _null_;
infile 'q.txt' dsd truncover;
input x $ y $; put 'D07 Q ' x y; run;""", ['D07 Q a"b c']))
    for job, expected in jobs:
        for limit in ("", LIMIT):
            _, _, log = run(root, exe, limit + job, strict=bool(limit))
            got = [s for s in log.splitlines() if s.startswith("D07 ")]
            if got != expected:
                raise ValueError((expected, got, log[-500:]))


def generated(root, exe, seed):
    rng = random.Random(seed)
    rows = []
    tokens = []
    for i in range(rng.randint(8, 18)):
        vals = [rng.randint(1, 40) for _ in range(rng.randint(1, 4))]
        rows.append(" ".join(str(v) for v in vals))
        tokens.extend(vals)
    (root / "gen.txt").write_text("\n".join(rows) + "\n")
    pairs = [f"D07 G {a} {b}" for a, b in zip(tokens[::2], tokens[1::2])]
    job = """data _null_;
infile 'gen.txt';
if _n_>%d then stop;
input a b @@;
put 'D07 G ' a b; run;""" % (len(pairs) + 2)
    slash = []
    for i in range(0, len(rows) - 1, 2):
        left = rows[i].split()[0]
        right = rows[i + 1].split()[0]
        slash.append(f"D07 S {left} {right}")
    slash_job = """data _null_;
infile 'gen.txt' truncover;
input a / b;
put 'D07 S ' a b; run;"""
    for limit in GENERATED_LIMITS:
        _, _, log = run(root, exe, limit + job, strict=bool(limit), kib=1024 if "1m" in limit else 256)
        got = [s for s in log.splitlines() if s.startswith("D07 G ")]
        if got != pairs:
            raise ValueError((seed, pairs, got, log[-400:]))
        _, _, log = run(root, exe, limit + slash_job, strict=bool(limit), kib=1024 if "1m" in limit else 256)
        got = [s for s in log.splitlines() if s.startswith("D07 S ")]
        if got != slash:
            raise ValueError((seed, slash, got, log[-400:]))
    # Each configuration checked the same rows.
    return len(pairs) + len(slash)


def failures(root, exe):
    (root / "hash.txt").write_text("a\nb\nc\n")
    for spec, message in (("#0", "line pointer is invalid"),
                          ("#999999999999999999999", "line pointer is out of range")):
        job = f"data _null_; infile 'hash.txt' truncover; input {spec} x $; put 'D07 X ' x; run;"
        _, _, log = run(root, exe, job, status=1)
        if message not in log or "D07 X " in log:
            raise ValueError(log)
        _, _, log = run(root, exe, LIMIT + job, strict=True, status=1)
        if "D07 X " in log:
            raise ValueError(log)

    os.mkfifo(root / "once")
    (root / "source").write_text("11\n22\n33\n")
    setup = "options memsize=128k; data dest; infile 'source' truncover; input x; run;"
    rejection(exe, root, setup,
              "data dest; infile 'once' truncover lrecl=80; input #0 x; run;",
              "Bounded execution required for DATA (ineligible_step)")
    rejection(exe, root, setup,
              "options memsize=32k; data dest; infile 'once' truncover lrecl=500000; input #3 x; run;",
              "MEMSIZE=32768 is too small")

    run(root, exe, "data o.old; label id='saved'; id=7; run;")
    files = [root / f"old.{ext}" for ext in ("sas7bdat", "csv", "labels")]
    saved = [p.read_bytes() for p in files]
    (root / "late.txt").write_text("1\n2\n")
    job = """options memsize=128k;
data o.old;
infile 'late.txt' stopover;
input x y;
put 'D07 LATE ' x; run;"""
    _, _, log = run(root, exe, job, strict=True, kib=128, status=1)
    if ("STOPOVER" not in log or "OPENSAS_OUTPUT" in log
            or saved != [p.read_bytes() for p in files]
            or resource_counts(log)["work_live"]):
        raise ValueError(log)


def interrupt(exe, root):
    # Interrupt after the first of three records in one INPUT group.
    run(root, exe, "data o.old; label id='saved'; id=7; run;")
    files = [root / f"old.{ext}" for ext in ("sas7bdat", "csv", "labels")]
    saved = [p.read_bytes() for p in files]
    pipe_path = root / "once"
    if pipe_path.exists():
        pipe_path.unlink()
    os.mkfifo(pipe_path)
    before = contents(root)
    job = """options memsize=128k;
data o.old;
infile 'once' truncover;
input a / b / c;
put 'D07 CANCEL ' a b c; run;"""
    with subprocess.Popen(**command(exe, root, job)) as proc:
        try:
            with fifo_writer(proc, root) as pipe:
                observer = os.open(root / "once", os.O_RDONLY | os.O_NONBLOCK)
                try:
                    pipe.write(b"11\n")
                    deadline = time.monotonic() + 5
                    while select.select([observer], [], [], 0)[0]:
                        if proc.poll() is not None or time.monotonic() >= deadline:
                            raise ValueError("CLI did not consume the first record")
                        time.sleep(0.005)
                    proc.send_signal(signal.SIGINT)
                finally:
                    os.close(observer)
            _, log = proc.communicate(timeout=5)
        finally:
            if proc.poll() is None:
                proc.kill()
    counts = resource_counts(log)
    if (proc.returncode != 1 or log.count("ERROR") != 1
            or "Execution cancelled by user." not in log or "D07 CANCEL " in log
            or "fallback=" in log or saved != [p.read_bytes() for p in files]
            or counts["work_live"] or contents(root) != before):
        raise ValueError(log)


def timing_case():
    setup = "data _null_; file 'held.txt'; do i=1 to 2048; j=i+1; put i j; end; run;"
    job = """options memsize=128k;
data _null_;
infile 'held.txt';
input a b @@;
total+a+b;
if a=2048 then put 'SUM ' total;
run;"""
    total = sum(i + (i + 1) for i in range(1, 2049))
    return "infile", setup, job, f"SUM {total}"


def check(exe, seed=3322):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        root = Path(tmp)
        reference(root, exe)
        stall(root, exe)
        stop_guards(root, exe)
        boundary(root, exe)
        ownership(root, exe)
        count = sum(generated(root, exe, seed + i) for i in range(8))
        failures(root, exe)
        if sys.platform == "darwin" or sys.platform.startswith("linux"):
            interrupt(exe, root)
    print(f"RECORD matched {len(EXPECTED)} SAS markers, {count} generated rows per configuration "
          f"({count * len(GENERATED_LIMITS)} total, seed={seed}) and recovery")


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
