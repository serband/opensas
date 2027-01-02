"""Verify concatenated SET against SAS 9.4 M9 and small boundary cases."""
from pathlib import Path
import random
import tempfile

from check_settings import run


PROGRAM = Path("tests/fixtures/stream_concat.sas").read_text()
SETUP, JOB = PROGRAM.split("data work.d01out;", 1)
JOB = "data work.d01out;" + JOB
LIMIT = "options memsize=256k;\n"
# SAS OnDemand 9.04.01M9P06052025. Keep the final pre-SET iteration,
# non-contributing IN= values and missing columns visible in the comparison.
REFERENCE = """D01 A 1 6 6 1 aaa 11 . . 1 0 0 0 0 0
D01 A 2 6 6 2 . . . 1 0 0 0 0 0
D01 A 3 6 6 3 BCD . 33 . 0 0 1 0 0 0
D01 A 4 6 6 4 bet . . . 0 0 1 0 0 0
D01 A 5 6 6 1 aaa 11 . . 0 0 0 1 0 0
D01 A 6 6 6 2 . . . 0 0 0 1 0 1
D01 B 1 4 3 BC . 33 . 0 1 0 0
D01 B 2 4 4 be . . . 0 1 0 0
D01 B 3 4 1 aa 11 . . 0 0 1 0
D01 B 4 4 2 . . . 0 0 1 1
D01 C 1 4 3 BCDEFG . 33 1 0 0
D01 C 2 4 4 beta . . 1 0 0
D01 C 3 4 1 aaa 11 . 0 1 0
D01 C 4 4 2 . . 0 1 1
D01 P 0
D01 Q 1 6 . . 0 0 0
D01 R 1 6 1 11 . 1 0 0 0
D01 Q 2 6 99 88 0 1 0
D01 R 2 6 2 . 88 1 0 0 0
D01 Q 3 6 99 88 0 1 0
D01 R 3 6 3 . 33 0 1 0 0
D01 Q 4 6 99 88 0 0 1
D01 R 4 6 4 99 . 0 1 0 0
D01 Q 5 6 99 88 0 0 1
D01 R 5 6 1 11 . 0 0 1 0
D01 Q 6 6 99 88 0 0 0
D01 R 6 6 2 . 88 0 0 1 1
D01 Q 7 6 99 88 1 0 0
D01 S 1 4 1 11 . 1 0 0
D01 S 2 4 4 . . 0 1 1
D01 T 1 4 1 1 0
D01 T 2 4 2 1 0
D01 T 3 4 3 1 0
D01 T 4 4 4 1 1""".splitlines()


def native(program):
    for name in ("d01a", "d01b", "d01e"):
        program = program.replace("work." + name, "o." + name)
    return program


def reference(root, exe):
    run(root, exe, native(SETUP))
    for program, strict in ((PROGRAM, False), (SETUP + LIMIT + JOB, True),
                            (LIMIT + native(JOB), True)):
        _, _, log = run(root, exe, program, strict=strict)
        rows = [" ".join(s.split()) for s in log.splitlines()
                if s.startswith("D01 ") and "VERSION" not in s]
        if rows != REFERENCE or (strict and log.count("scan=concat ") != 7):
            raise ValueError(log)

def boundary(root, exe):
    run(root, exe, """data o.one;
length tag $7;
do id=1 to 1025;
x=2*id;
tag='left';
output;
end;
run;
data o.two;
length tag $15;
do id=1 to 1023;
y=3*id;
tag='right-hand';
output;
end;
run;""")
    _, _, log = run(root, exe, """options memsize=192k;
data w; set o.one; run;
data comb;
length prev $7;
set w(in=a) o.two(in=b) work.w(in=c obs=1024) end=last nobs=n;
retain t 0;
t=t+1;
prev=lag(tag);
flag=a+2*b+3*c;
if last then flag=flag+10;
total=n;
run;
data _null_; set comb; put 'OUT ' t total id tag x y flag prev;run;""", strict=True, kib=192)
    if ("member=w storage=disk" not in log or "member=comb storage=disk" not in log
            or "scan=concat " not in log or "rows=3072 selected=3072" not in log):
        raise ValueError(log[:800])
    rows = [s.split()[1:] for s in log.splitlines() if s.startswith("OUT ")]
    previous = []
    i = 0
    for flag, size in enumerate((1025, 1023, 1024), 1):
        for key in range(1, size + 1):
            tag, x, y = ("right-h", ".", str(3 * key)) if flag == 2 else ("left", str(2 * key), ".")
            expected = [str(i + 1), "3073", str(key), tag, x, y, str(flag + 10 * (i == 3071))] + previous
            if i >= len(rows) or rows[i] != expected:
                raise ValueError((i, rows[i:i+1], expected))
            previous = [tag]
            i += 1
    if len(rows) != i:
        raise ValueError(len(rows))


def windows(root, exe, seed):
    # Rewind the same two readers with different options at each occurrence.
    rng = random.Random(seed)
    for _ in range(8):
        members, expected = [], []
        total = 0
        choices = [("one", 1025, "left"), ("two", 1023, "right-hand")]
        inputs = choices + rng.choices(choices, k=rng.randrange(1, 8))
        rng.shuffle(inputs)
        for name, size, tag in inputs:
            end = rng.choice((0, 1, 6, 11))
            start = rng.randrange(1, min(5, end) + 1) if end else 1
            members.append(f"o.{name}(in={name} firstobs={start} obs={end})")
            total += size
            for j in range(start, end + 1):
                expected.append([str(2 * j), tag, str(int(name == "one")), str(int(name == "two"))])
        job = f"""data _null_;
length tag $15;
set {' '.join(members)} end=last nobs=n;
where mod(id,2)=0;
put 'HIT ' id tag one two last n;
run;"""
        _, _, log = run(root, exe, LIMIT + job, strict=True)
        rows = [s.split()[1:] for s in log.splitlines() if s.startswith("HIT ")]
        if rows != [row + [str(int(i == len(expected))), str(total)] for i, row in enumerate(expected, 1)]:
            raise ValueError((seed, job, log[:1500]))


def pinned(root, exe):
    # Nine distinct files and an in-place destination. Keeping all decoded
    # pages would exceed this limit. Repeat the destination after a rewind.
    run(root, exe, "".join(f"data o.m{i}; id={i}; run;" for i in range(9)))
    names = " ".join(f"o.m{i}" for i in range(9))
    job = f"""options memsize=96k; data o.m1;
set {names} o.m1 end=last nobs=n;
atend=last;
count=n;
run;"""
    _, _, log = run(root, exe, job, strict=True, kib=96)
    if "scan=concat " not in log or "sink=native rows=10 selected=10" not in log:
        raise ValueError(log)
    _, _, log = run(root, exe, LIMIT + "data _null_;set o.m1;put 'ID ' id atend count;run;", strict=True)
    rows = [s for s in log.splitlines() if s.startswith("ID ")]
    if rows != [f"ID {i} 0 10" for i in range(9)] + ["ID 1 1 10"]:
        raise ValueError(log)


def atomic(root, exe):
    run(root, exe, "data o.safe; id=888; run; data o.bad; length id $4; id='no'; run;")
    dest = root / "safe.sas7bdat"
    before = dest.read_bytes()
    run(root, exe, LIMIT + "data o.safe; set o.d01a o.d01b; by id; run;",
        strict=True, refusal=("data", "ineligible_step"))
    for job, message in (("set o.d01a o.bad;", "both character and numeric"),
                         ("set o.d01a o.d01b; where x>0;", "Variable x is not on file")):
        _, _, log = run(root, exe, LIMIT + "data o.safe;" + job + "run;", strict=True, status=1)
        if message not in log or dest.read_bytes() != before:
            raise ValueError(log)
    # Leave the metadata intact but hide the observations in the second file's
    # MIX page so the reader only discovers the damage after writing two rows.
    member = root / "d01b.sas7bdat"
    data = bytearray(member.read_bytes())
    page = int.from_bytes(data[200:204], "little")
    if data[page+32:page+34] != b"\x00\x02":
        raise ValueError("expected a MIX page")
    data[page+34:page+36] = data[page+36:page+38]
    member.write_bytes(data)
    job = "data o.safe; set o.d01a o.d01b; put 'BEFORE ' id; run;"
    _, _, log = run(root, exe, LIMIT + job, strict=True, status=1)
    if "BEFORE 1\nBEFORE 2" not in log or "(Damaged)" not in log or dest.read_bytes() != before:
        raise ValueError(log)


def check(exe, seed=3315):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        root = Path(tmp)
        reference(root, exe)
        boundary(root, exe)
        windows(root, exe, seed)
        pinned(root, exe)
        atomic(root, exe)
    print(f"Concatenated SET matched SAS, disk WORK boundaries, seed={seed} windows and replacement checks")


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
