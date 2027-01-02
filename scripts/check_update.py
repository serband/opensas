"""Compare ordered UPDATE with SAS 9.4 M9 and a keyed transaction model."""
from pathlib import Path
import random
import re
import tempfile

from check_settings import run
from engine_verify import resource_counts


PROGRAM = Path("tests/fixtures/stream_update.sas").read_text()
SETUP, JOB = PROGRAM.split("data work.d03out;", 1)
JOB = "data work.d03out;" + JOB
LIMIT = "options memsize=256k;\n"
WARNING = "WARNING: The MASTER data set contains more than one observation for a BY group."
# SAS OnDemand 9.04.01M9P06052025. Compare PUT lines both inside
# the DATA program and after reading back the observations written.
REFERENCE = """D03 M 1 . Z 10 base 9 1 1 1 1 1 1 0 0
D03 M 2 A Y 7 add 1 0 1 1 1 1 1 0 0
D03 M 3 1 B 91 edit 5 1 1 1 0 1 0 0 0
D03 M 4 1 B 91 edit 6 1 1 0 0 0 1 0 0
D03 M 5 1 A A one 7 1 1 0 1 1 1 0 0
D03 M 6 2 C . new 8 1 1 1 0 1 1 0 0
D03 M 7 2 A 22 same . 1 0 0 1 1 1 0 0
D03 M 8 3 D 31 ins 3 0 1 1 0 1 0 0 0
D03 M 9 3 D 31 end 3 0 1 0 1 0 1 0 0
D03 M 10 4 K 41 tail . 1 0 1 1 1 1 0 0
D03 M 11 5 H 51 last 5 0 1 1 1 1 1 1 0
D03 N 1 . Z . 9 1 1 0
D03 N 2 A Y 7 add 1 0 1 0
D03 N 3 1 B 91 edit 5 1 1 0
D03 N 4 1 B . 6 1 1 0
D03 N 5 1 A A 7 1 1 0
D03 N 6 2 C _ new 8 1 1 0
D03 N 7 2 A 22 same . 1 0 0
D03 N 8 3 D 31 ins 3 0 1 0
D03 N 9 3 D . end . 0 1 0
D03 N 10 4 K 41 tail . 1 0 0
D03 N 11 5 H 51 last 5 0 1 1
D03 W 1 1 B 91 edit 5 1 1 1 0 0
D03 W 2 1 B 91 edit 6 1 1 0 0 0
D03 W 3 1 A A 7 0 1 0 1 0
D03 W 4 2 C . new 8 1 1 1 0 0
D03 W 5 2 A 22 same . 1 0 0 1 0
D03 W 6 3 D 31 ins 3 0 1 1 1 1
D03 S 1 . Z 1 0
D03 S 2 A Y 1 0
D03 S 3 1 B 1 0
D03 S 4 1 B 1 0
D03 S 5 1 A 1 0
D03 S 6 2 C 1 0
D03 S 7 2 A 1 0
D03 S 8 3 D 1 0
D03 S 9 3 D 1 0
D03 S 10 4 K 1 0
D03 S 11 5 H 1 1
D03 E 1
D03 D 1 1 10 . 1 0 1 1 0 0
D03 D 2 2 7 1 1 1 1 0 0 0
D03 D 3 2 107 2 0 1 0 0 0 0
D03 D 4 2 21 . 1 0 0 0 0 1
D03 D 5 2 22 . 1 0 0 1 0 1
D03 D 6 3 30 . 1 0 1 1 0 0
D03 D 7 4 9 4 0 1 1 0 0 0
D03 D 8 4 109 5 0 1 0 1 1 0
D03 O 1 110 .
D03 O 2 207 2
D03 O 2 121 .
D03 O 2 122 .
D03 O 3 130 .
D03 O 4 209 5
D03 X . Z 55 9
D03 X A Y 55 add 1
D03 X 1 B 55 edit 5
D03 X 1 B 55 edit 6
D03 X 1 A 55 7
D03 X 2 C 55 new 8
D03 X 3 D 55 ins 3
D03 X 3 D 55 end 3
D03 X 5 H 55 last 5
D03 R . Z 10 base 9
D03 R A Y 7 add 1
D03 R 1 B 91 edit 6
D03 R 1 A A one 7
D03 R 2 C . new 8
D03 R 2 A 22 same .
D03 R 3 D 31 end 3
D03 R 4 K 41 tail .
D03 R 5 H 51 last 5
D03 F 1 1 10 . 1 0 1 1 0 0
D03 F 2 2 7 1 1 1 1 0 0 0
D03 F 3 2 7 2 1 1 0 0 0 0
D03 F 4 2 21 . 1 0 0 0 0 1
D03 F 5 2 22 . 1 0 0 1 0 1
D03 F 6 3 30 . 1 0 1 1 0 0
D03 F 7 4 9 4 0 1 1 0 0 0
D03 F 8 4 9 5 0 1 0 1 1 0
D03 T 1 .
D03 T 2 .
D03 T 3 Z
D03 T 4 .
D03 P 1 . .
D03 K 1 . . 1 1 1 1 0
D03 P 2 . .
D03 K 2 . blue 22 1 1 1 1 0
D03 P 3 . blue 22
D03 K 3 1 one 1 1 0 1 1 0
D03 P 4 1 one 1
D03 K 4 1 b 2 0 0 1 1 0
D03 P 5 1 b 2
D03 K 5 1 b 3 0 1 1 1 0
D03 P 6 1 b 3
D03 K 6 2 Z 1 1 1 1 0
D03 P 7 2 Z
D03 K 7 3 . 1 1 0 1 1
D03 P 8 3 .
D03 Z . .
D03 Z . blue 22
D03 Z 2 Z
D03 Z 3 .
D03 A _ red 11 1 0 0
D03 A . blue 22 1 0 0
D03 A 1 one 33 1 0 0
D03 A 2 two 44 1 0 1
D03 C 1 33
D03 C 2 __ 44
D03 C 3 _abc .
D03 C 4 _ .
D03 C 5 .
D03 U 1 _ 33
D03 U 2 __ 44
D03 U 3 _abc .
D03 U 4 _ .
D03 U 5 _ .""".splitlines()


def native(program):
    return re.sub(r"work\.(d03(?:m|t|e|dup|change|single|extra|a|b|char))\b", r"o.\1", program)


def reference(root, exe):
    run(root, exe, native(SETUP))
    for program, strict in ((PROGRAM, False), (SETUP + LIMIT + JOB, True),
                            (LIMIT + native(JOB), True)):
        _, _, log = run(root, exe, program, strict=strict)
        rows = [" ".join(s.split()) for s in log.splitlines()
                if s.startswith("D03 ") and "VERSION" not in s]
        if rows != REFERENCE or log.count(WARNING) != 4:
            raise ValueError(log)
        if strict and log.count("scan=update ") != 13:
            raise ValueError(log)


def boundary(root, exe):
    run(root, exe, """data o.m;
length k $4 tag $12;
k='B';tag='master';
do id=1 to 1026; x=id; output; end;
run;
data o.t;
length k $4 tag $12;
k='B'; id=1;
do y=1 to 2049;
x=.; tag=' ';
if y=1 then do; tag='first'; x=91; end;
if y=1025 then tag='held';
output;
end;
id=1026; tag='last'; x=.A; y=2050; output;
k='C'; id=2000; tag='insert'; x=80; y=2051; output;
run;""")
    job = """options memsize=128k;
data changes;set o.t;run;
data applied;
update o.m(in=a) changes(in=b) end=done;
by k id;
if id=1 then x=x+1;
mask=a+2*b;
iter=_n_;
final=done;
run;
data _null_;
set applied;
put 'ROW ' k id x tag y mask iter final;
run;"""
    expected = ["ROW B 1 2140 held 2049 3 2049 0"]
    expected.extend(f"ROW B {i} {i} master . 1 {2048 + i} 0" for i in range(2, 1026))
    expected.extend(["ROW B 1026 A last 2050 3 3074 0", "ROW C 2000 80 insert 2051 2 3075 1"])
    for kib, storage in ((128, "disk"), (1024, "memory")):
        _, _, log = run(root, exe, job.replace("128k", f"{kib}k"), strict=True, kib=kib)
        rows = [s for s in log.splitlines() if s.startswith("ROW ")]
        plan = next(s for s in log.splitlines() if "scan=update " in s)
        counts = resource_counts(log)
        if (rows != expected or "rows=3077 selected=3077" not in plan or "output=1027" not in plan
                or any(f"member={name} storage={storage}" not in log for name in ("changes", "applied"))):
            raise ValueError((plan, log[:800]))
        size = 147768 if storage == "disk" else 0
        if counts["temp_written"] != size or counts["temp_read"] != size:
            raise ValueError(counts)
        print(plan, counts)

    # Grow a single transaction group without growing the result.
    peaks = []
    for n in (65, 513, 1025, 2049):
        job = f"""options memsize=128k;
data _null_;
update o.m(obs=1) o.t(obs={n}) end=done;
by k id;
if done then put 'END ' _n_ x tag y;
run;"""
        _, _, log = run(root, exe, job, strict=True, kib=128)
        tail = [s for s in log.splitlines() if s.startswith("END ")]
        stats = resource_counts(log)
        tag = "first" if n < 1025 else "held"
        if (tail != [f"END {n} 91 {tag} {n}"] or "scan=update " not in log
                or stats["temp_written"] or stats["temp_read"]):
            raise ValueError(log)
        peaks.append(stats["operator_peak"])
    if not peaks[0] or min(peaks) != max(peaks):
        raise ValueError(peaks)
    print(f"65 to 2049 transactions on one key used {peaks[0]} tracked bytes and zero temporary I/O")


def repeated(root, exe):
    # Replacing a file read through two independent ranges must wait
    # for both cursors. Verify the result from another CLI process.
    job = """data o.d03single;
UPDATE o.d03single(in=a obs=1) o.d03single(in=b firstobs=2) END=done;
by id;
side=a+2*b; final=done;
run;"""
    _, _, log = run(root, exe, LIMIT + job, strict=True)
    if "scan=update " not in log or "sink=native rows=3 selected=2" not in log:
        raise ValueError(log)
    read = "data _null_;set o.d03single;put 'NEW ' id x side final;run;"
    _, _, log = run(root, exe, LIMIT + read, strict=True)
    if [s for s in log.splitlines() if s.startswith("NEW ")] != ["NEW 1 11 1 0", "NEW 3 33 2 1"]:
        raise ValueError(log)


def generated(root, exe, seed):
    # Group independently of the executor. Each master row produces
    # one automatic output. Only its first occurrence gets changes.
    rng = random.Random(seed)
    tables = [[], []]
    groups = {}
    for id_ in range(1, 25):
        masters, changes = [], []
        for _ in range(rng.randrange(3)):
            masters.append((str(rng.randrange(100)), "base"))
        for _ in range(rng.randrange(5)):
            x = rng.choice((".", ".A", "._", str(rng.randrange(100))))
            changes.append((x, rng.choice(("one", ".", "two"))))
        if masters or changes:
            groups[id_] = (masters, changes)
        for table, records in zip(tables, (masters, changes)):
            table.extend(f"{id_} {x} {tag}" for x, tag in records)
    setup = "".join(f"data o.{name};input id x tag $;datalines;\n" + "\n".join(rows) + "\n;\nrun;\n"
                    for name, rows in zip(("base", "delta"), tables))
    run(root, exe, setup)
    count = 0
    for overwrite in (False, True):
        expected = []
        iteration = 0
        for id_, (masters, changes) in groups.items():
            for i, (x, tag) in enumerate(masters or [(".", ".")]):
                applied = changes if i == 0 else []
                iteration += max(1, len(applied))
                for value, text in applied:
                    if overwrite or value != ".":
                        x = value if overwrite or value != "._" else "."
                    if overwrite or text != ".":
                        tag = text
                mask = int(bool(masters)) + 2 * int(bool(applied))
                expected.append([str(id_), x.lstrip(".") or ".", tag, str(mask), str(iteration)])
        mode = "nomissingcheck" if overwrite else "missingcheck"
        job = f"""data applied;
update o.base(in=a) o.delta(in=b) updatemode={mode};
by id;
mask=a+2*b;
iter=_n_;
run;
data _null_; set applied;
if missing(tag) then tag='.';
put 'GEN ' id x tag mask iter;
run;"""
        for limit in ("", LIMIT):
            _, _, log = run(root, exe, limit + job, strict=bool(limit))
            rows = [s.split()[1:] for s in log.splitlines() if s.startswith("GEN ")]
            if rows != expected or (limit and "scan=update " not in log):
                raise ValueError((seed, mode, limit, rows[:4], expected[:4], log[-550:]))
        count += len(expected)
    return count


def failure(root, exe):
    run(root, exe, """data o.old;id=77;run;
data o.bad;
do id=1 to 1100;output;end;
id=1099;output;
run;
data o.back;id=1;x=1;output;id=4;x=4;output;id=2;x=2;output;run;""")
    dest = root / "old.sas7bdat"
    before = dest.read_bytes()
    # Before a read, an otherwise undeclared bare PUT variable starts
    # numeric. SAS rejects both incoming character definitions of V.
    bad = "data o.old;put 'PRE ' v;update o.d03a o.d03b;by id;run;"
    for mode in ("", LIMIT):
        _, _, log = run(root, exe, mode + bad, strict=bool(mode), status=1)
        if ("both character and numeric" not in log or "PRE " in log
                or dest.read_bytes() != before):
            raise ValueError(log[:700])
    for kib, body, message in (
        (128, "update o.m o.t;", "BY statement is required"),
        (128, "update o.m o.t;by notsorted id;", "BY NOTSORTED is not valid"),
        (128, "update o.m o.t;by y;", "BY variable y is not on input data set"),
        (128, "update o.m o.bad;by id;if id=1098 then put 'LATE';", "LATE\nERROR: BY variables"),
        (128, "update o.bad o.m;by id;if id=1098 then put 'LATE';", "LATE\nERROR: BY variables"),
        (128, "update o.d03single o.back;by id;put 'D03 B ' _n_ id x;", "D03 B 2 3 33\nERROR: BY variables"),
        (48, "update o.m o.t;by k id;", "MEMSIZE=49152 is too small"),
    ):
        job = f"options memsize={kib}k;data o.old;{body}run;"
        _, _, log = run(root, exe, job, strict=True, kib=kib, status=1)
        if "o.back" in body and "D03 B 1 1 1" not in log:
            raise ValueError(log)
        if message not in log or dest.read_bytes() != before or log.count("ERROR") != 1:
            raise ValueError(log[:700])
    run(root, exe, LIMIT + "data o.old;update o.m o.t o.m;by id;run;",
        strict=True, refusal=("data", "ineligible_step"))
    if dest.read_bytes() != before:
        raise ValueError("Declined UPDATE replaced its target")
    # Leave the descriptor intact but hide rows on the last DATA page.
    path = root / "t.sas7bdat"
    data = bytearray(path.read_bytes())
    last = len(data) - int.from_bytes(data[204:208], "little")
    if data[last+32:last+34] != b"\x00\x01":
        raise ValueError("Expected a final DATA page")
    data[last+34:last+36] = b"\x00\x00"
    path.write_bytes(data)
    job = """data o.old;update o.m o.t;by k id;
if _n_=1100 then put 'IN GROUP';
output;
run;"""
    _, _, log = run(root, exe, LIMIT + job, strict=True, status=1)
    if "IN GROUP" not in log or "(Damaged)" not in log or dest.read_bytes() != before:
        raise ValueError(log)


def timing_case():
    # Keep one change per key so older interpreters execute the same
    # number of statements. Never time a wrong answer or a new fallback.
    setup = """data o.m;do id=1 to 1026; x=id;output;end;run;
data o.t;do id=1 to 1027;x=id+1;output;end;run;"""
    job = """options memsize=128k;data _null_;
update o.m o.t end=done;
by id;
retain s 0;
s=s+x;
if done then put 'SUM ' _n_ s;
run;"""
    expected = f"SUM 1027 {sum(range(2, 1029))}"
    return "update", setup, job, expected


def check(exe, seed=3318):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as temp:
        root = Path(temp)
        reference(root, exe)
        boundary(root, exe)
        count = generated(root, exe, seed)
        failure(root, exe)
        repeated(root, exe)
    print(f"UPDATE matched SAS, disk WORK, {count} generated outputs (seed={seed}) and recovery checks")


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
