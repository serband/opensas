"""SAS 9.4 checks for named, conditional and implicit DATA outputs."""
from pathlib import Path
import random
import re
import tempfile

from check_settings import run
from engine_verify import resource_counts


PROGRAM = Path("tests/fixtures/stream_outputs.sas").read_text()
SETUP, BODY = PROGRAM.split("data d05a(", 1)
BODY = "data d05a(" + BODY
LIMIT = "options memsize=256k;\n"

# SAS OnDemand 9.04.01M9P06052025, in program order. An obsolete KEEP=
# name also produced two warnings after statement-form RENAME (P and Q).
EXPECTED = """D05 LAST WORK.D05E 0
D05 A id=1 first=10 _ERROR_=0 _N_=1
D05 A id=1 first=11 _ERROR_=0 _N_=2
D05 A id=3 first=99 _ERROR_=0 _N_=3
D05 B id=1 second=10 _ERROR_=0 _N_=1
D05 B id=2 second=20 _ERROR_=0 _N_=2
D05 B id=3 second=99 _ERROR_=0 _N_=3
D05 C tag=TWO id=2 _ERROR_=0 _N_=1
D05 C tag=ABC id=3 _ERROR_=0 _N_=2
D05 EMPTY 0
D05 LAST WORK.D05G 4
D05 F tag=ABC id=1 v=10 _ERROR_=0 _N_=1
D05 F tag=ABC id=3 v=30 _ERROR_=0 _N_=2
D05 F tag=ABC id=4 v=40 _ERROR_=0 _N_=3
D05 G amount=10 _ERROR_=0 _N_=1
D05 G amount=30 _ERROR_=0 _N_=2
D05 G amount=40 _ERROR_=0 _N_=3
D05 G amount=444 _ERROR_=0 _N_=4
D05 H id=3 v=30 _ERROR_=0 _N_=1
D05 H id=4 v=40 _ERROR_=0 _N_=2
D05 I tag=ABC id=3 _ERROR_=0 _N_=1
D05 I tag=ABC id=4 _ERROR_=0 _N_=2
D05 J tag=ABC id=2 v=20 _ERROR_=0 _N_=1
D05 K tag=ABC id=1 v=10 _ERROR_=0 _N_=1
D05 K tag=ABC id=1 v=10 _ERROR_=0 _N_=2
D05 M id=1 cost=110 _ERROR_=0 _N_=1
D05 M id=2 cost=120 _ERROR_=0 _N_=2
D05 M id=3 cost=30 _ERROR_=0 _N_=3
D05 M id=3 cost=130 _ERROR_=0 _N_=4
D05 M id=4 cost=40 _ERROR_=0 _N_=5
D05 M id=4 cost=140 _ERROR_=0 _N_=6
D05 N tag=ABC id=1 _ERROR_=0 _N_=1
D05 N tag=ABC id=2 _ERROR_=0 _N_=2
D05 N tag=ABC id=3 _ERROR_=0 _N_=3
D05 N tag=ABC id=4 _ERROR_=0 _N_=4
D05 P v=10 _ERROR_=0 _N_=1
D05 P v=20 _ERROR_=0 _N_=2
D05 P v=30 _ERROR_=0 _N_=3
D05 P v=40 _ERROR_=0 _N_=4
D05 Q tag=ABC _ERROR_=0 _N_=1
D05 Q tag=ABC _ERROR_=0 _N_=2
D05 Q tag=ABC _ERROR_=0 _N_=3
D05 Q tag=ABC _ERROR_=0 _N_=4
D05 X seq=1 v=10 _ERROR_=0 _N_=1
D05 X seq=2 v=20 _ERROR_=0 _N_=2
D05 X seq=3 v=30 _ERROR_=0 _N_=3
D05 X seq=4 v=40 _ERROR_=0 _N_=4
D05 Y tag=ABC key=1 _ERROR_=0 _N_=1
D05 Y tag=ABC key=2 _ERROR_=0 _N_=2
D05 Y tag=ABC key=3 _ERROR_=0 _N_=3
D05 Y tag=ABC key=4 _ERROR_=0 _N_=4
D05 U tag=ABC id=3 v=30 _ERROR_=0 _N_=1
D05 V tag=ABC id=1 v=10 _ERROR_=0 _N_=1
D05 V tag=ABC id=3 v=30 _ERROR_=0 _N_=2
D05 CARDS 1 abc
D05 CARDS 2 def
D05 S1 1 10
D05 S1 2 777
D05 S1 3 30
D05 S2 1 10
D05 S2 2 20
D05 S2 2 777
D05 S2 3 30
D05 L1 1 2
D05 L1 2 4
D05 L1 3 6
D05 L1 4 8
D05 L2 3
D05 EMPTY 0""".splitlines()


def reference(root, exe):
    run(root, exe, SETUP.replace("work.", "o."))
    native = re.sub(r"(?i)\bd05(?:[a-z]|cards\d|sel\d|loop\d)\b", lambda m: "o." + m.group(), BODY)
    native = native.replace("work.o.", "o.").replace("work.d05src", "o.d05src")
    for program, strict in ((PROGRAM, False), (SETUP + LIMIT + BODY, True), (LIMIT + native, True)):
        _, _, log = run(root, exe, program, strict=strict)
        rows = [" ".join(s.split()).replace("LAST O.", "LAST WORK.")
                for s in log.splitlines() if s.startswith("D05 ")]
        if rows != EXPECTED or log.count("has never been referenced") != 2:
            raise ValueError((rows, log[-700:]))
        if strict and (log.count("sink=multiple ") != 11 or log.count("OPENSAS_OUTPUT ") != 25
                       or "rows=0 columns=1" not in log):
            raise ValueError(log[:1100])
    for mode in ("", LIMIT):
        job = "data d05r d05s;set o.d05src; put 'BAD';if 0 then output d05bad;run;"
        _, _, log = run(root, exe, mode + job, strict=bool(mode), status=1)
        if "not in the list of output data sets" not in log or "BAD" in log:
            raise ValueError(log)


def generated(root, exe, seed):
    rng = random.Random(seed)
    source = [(i, rng.randrange(-25, 26), rng.choice(("AA", "bb", "Z"))) for i in range(1, 54)]
    program = "data o.q;length tag $3;\n"
    program += "".join(f"id={i};x={x};tag='{tag}';output;\n" for i, x, tag in source)
    run(root, exe, program + "run;")
    cutoff = rng.randint(-9, 9)
    divisor = rng.randint(2, 6)
    job = f"""data a(keep=id x rename=(x=y)) b(drop=tag where=(x>{cutoff})) c(keep=id tag);
set o.q;
if x<0 then do;output a;x=-x;end;
if mod(id,{divisor})=0 then do;output;delete;end;
if x<10 then output b c;
else do;output b; x=x+1;output a a;end;
run;
data _null_;set a;put 'G A ' id y;run;
data _null_;set b;put 'G B ' id x;run;
data _null_;set c;put 'G C ' id tag;run;"""
    a, b, c = [], [], []
    for i, x, tag in source:
        if x < 0:
            a.append(f"G A {i} {x}")
            x = -x
        if x > cutoff:
            b.append(f"G B {i} {x}")
        if i % divisor == 0:
            a.append(f"G A {i} {x}")
            c.append(f"G C {i} {tag}")
        elif x < 10:
            c.append(f"G C {i} {tag}")
        else:
            a.extend([f"G A {i} {x+1}"] * 2)
    for mode in ("", LIMIT):
        _, _, log = run(root, exe, mode + job, strict=bool(mode))
        rows = [line for line in log.splitlines() if line.startswith("G ")]
        if rows != a + b + c:
            raise ValueError((seed, rows[:8], (a+b+c)[:8]))
    return len(a+b+c)


def boundary(root, exe):
    setup = """data o.src;length tag $4;do id=1 to 2049;
v=id*3;tag='word';output;end;run;"""
    run(root, exe, setup)
    job = """data hot(keep=id v) copy(keep=id tag) rare(keep=tag) o.even(keep=id v rename=(v=val));
set o.src;
output hot copy;
if mod(id,2)=0 then output o.even;
if id=2049 then output rare;
run;
data hot(keep=id) upper(keep=v);
set hot;
if id<1025 then output hot;else output upper;
run;
data _null_;set hot;put 'R H ' id;run;
data _null_;set upper;put 'R U ' v;run;
data _null_;set copy;put 'R C ' id tag;run;
data _null_;set rare;put 'R L ' tag;run;
data _null_;set o.even;put 'R E ' id val;run;"""
    expected = ([f"R H {i}" for i in range(1, 1025)]
                + [f"R U {3*i}" for i in range(1025, 2050)]
                + [f"R C {i} word" for i in range(1, 2050)]
                + ["R L word"] + [f"R E {i} {3*i}" for i in range(2, 2050, 2)])
    for kib, storage in ((128, "disk"), (1024, "memory")):
        _, _, log = run(root, exe, f"options memsize={kib}k;\n" + job, strict=True, kib=kib)
        counts = resource_counts(log)
        if ([s for s in log.splitlines() if s.startswith("R ")] != expected
                or f"member=hot storage={storage} rows=2049" not in log
                or f"member=copy storage={storage} rows=2049" not in log
                or "member=rare storage=memory rows=1" not in log
                or log.count("sink=multiple ") != 2 or "materialized" in log
                or bool(counts["temp_written"]) != (kib == 128)):
            raise ValueError((counts, log[:1500], log[-400:]))
        print(storage, len(expected), counts)

    peaks = set()
    for n in (65, 513, 2049):
        job = f"""options memsize=128k;
data a b(keep=id) c(keep=tag);set o.src(obs={n});output;run;"""
        _, _, log = run(root, exe, job, strict=True, kib=128)
        if log.count(f"rows={n} columns=") != 3:
            raise ValueError(log)
        peaks.add(resource_counts(log)["operator_peak"])
    if len(peaks) != 1:
        raise ValueError(peaks)
    print("Three destinations, 65 through 2049 observations, peak", peaks.pop())

    # Four tiny spools fit easily when packed, but their expanded Values
    # would exceed the combined allowance for all four destinations.
    job = """data a b c d;length tag $1;
do i=1 to 1024;tag='q';output;end;drop i;run;
data _null_;set a b c d end=e;if e then put 'EXPAND ' _n_ tag;run;"""
    for kib, storage in ((128, "disk"), (1024, "memory")):
        _, _, log = run(root, exe, f"options memsize={kib}k;\n" + job, strict=True, kib=kib)
        if "EXPAND 4096 q" not in log or log.count(f"storage={storage} rows=1024 width=1") != 4:
            raise ValueError(log)


def other_sources(root, exe):
    (root / "numbers").write_text("1\n2\n3\n")
    job = """options memsize=128k;
data a(keep=id v) b(keep=id) empty(keep=v);
do id=1 to 2049;v=2*id;output a;if id=3 then output b;end;
run;
data _null_;set b;put 'T B ' id;run;
data lo hi;
input id tag $;
if id=1 then output lo;else output hi;
datalines;
1 abc
2 def
;
run;
data _null_;set lo hi;put 'T C ' id tag;run;
data one two;infile 'numbers' truncover;input id;
if id<3 then output one;else output two;
run;
data _null_;set two one;put 'T F ' id;run;
data up down;do p=3 to 1 by -1;set a point=p;
if id=2 then output up;else output down;end;stop;run;
data _null_;set up down;put 'T P ' id v;run;"""
    _, _, log = run(root, exe, job, strict=True, kib=128)
    expected = ["T B 3", "T C 1 abc", "T C 2 def", "T F 3", "T F 1", "T F 2",
                "T P 2 4", "T P 3 6", "T P 1 2"]
    if ([line for line in log.splitlines() if line.startswith("T ")] != expected
            or "member=a storage=disk" not in log or log.count("sink=multiple ") != 4
            or "member=empty sink=work rows=0 columns=1" not in log):
        raise ValueError(log[:1900])

    # Match-merge sees both duplicate changes. UPDATE emits one automatic
    # result per master key to each of its two destinations.
    job = """options memsize=128k;
data base changes;
do id=1 to 3;v=10*id;output base;if id=2 then do;v=28;output changes;v=29;output changes;end;end;
run;
data both(keep=id v) solo(keep=id v);merge base changes(in=t);by id;
if t then output both;else output solo;run;
data latest(keep=id v) audit(keep=id);update base changes;by id;run;
data _null_;set both;put 'T M ' id v;run;
data _null_;set solo;put 'T S ' id v;run;
data _null_;set latest;put 'T U ' id v;run;
data _null_;set audit;put 'T A ' id;run;"""
    _, _, log = run(root, exe, job, strict=True, kib=128)
    expected = ["T M 2 28", "T M 2 29", "T S 1 10", "T S 3 30",
                "T U 1 10", "T U 2 29", "T U 3 30", "T A 1", "T A 2", "T A 3"]
    if ([line for line in log.splitlines() if line.startswith("T ")] != expected
            or log.count("sink=multiple ") != 3):
        raise ValueError(log)


def recovery(root, exe):
    run(root, exe, """data o.old(index=(id));id=7;run;
data o.peer;label id='saved';id=8;run;""")
    files = [root / f"{name}.{ext}" for name in ("old", "peer")
             for ext in ("sas7bdat", "csv", "labels")]
    saved = [p.read_bytes() for p in files]
    for job, expect in (
            ("libname q '.';data o.old q.old;set o.src;run;", "Duplicate DATA output"),
            ("data o.old o.peer(index=(bad));set o.src;run;", "does not exist"),
            ("data o.old o.peer;set o.src;output o.old; if 0 then output bad;run;", "not in the list"),
            ("options memsize=48k;data o.old o.peer;set o.src;run;", "MEMSIZE=")):
        _, _, log = run(root, exe, LIMIT + job, strict=True, status=1)
        if expect not in log or saved != [p.read_bytes() for p in files]:
            raise ValueError(log)

    # Fail only once the first pages and several WORK buffers have been
    # staged. Source damage must not replace any target or its companions.
    src = root / "src.sas7bdat"
    data = bytearray(src.read_bytes())
    last = len(data) - int.from_bytes(data[204:208], "little")
    if data[last+32:last+34] != b"\x00\x01":
        raise ValueError("Expected a final DATA page")
    data[last+34:last+36] = b"\x00\x00"
    src.write_bytes(data)
    job = """options memsize=128k;data o.old w o.peer;
set o.src;output;if id=1000 then put 'STAGED ' id;run;"""
    _, _, log = run(root, exe, job, strict=True, kib=128, status=1)
    if ("STAGED 1000" not in log or "Damaged" not in log or not resource_counts(log)["temp_written"]
            or saved != [p.read_bytes() for p in files] or "OPENSAS_OUTPUT" in log):
        raise ValueError(log)


def timing_case():
    setup = "data o.src;do id=1 to 2049;v=2*id;output;end;run;"
    job = """options memsize=128k;
data odd even(keep=id);
set o.src;
if mod(id,2)=0 then output even;else output odd;
run;
data _null_;set even odd end=e;
retain total 0;total=total+id;
if e then put 'SUM ' _n_ total;run;"""
    return "multiple", setup, job, f"SUM 2049 {sum(range(1, 2050))}"


def check(exe, seed=3320):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        root = Path(tmp)
        reference(root, exe)
        count = sum(generated(root, exe, seed+i) for i in range(8))
        boundary(root, exe)
        other_sources(root, exe)
        recovery(root, exe)
    print(f"OUTPUT matched {len(EXPECTED)} SAS markers, {count} generated rows per path (seed={seed}) and recovery")


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
