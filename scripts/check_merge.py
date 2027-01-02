"""DATA step MERGE checks against SAS 9.4 M9 and independent row and group models."""
from itertools import zip_longest
from pathlib import Path
import random
import tempfile

from check_settings import run
from engine_verify import resource_counts


PROGRAM = Path("tests/fixtures/stream_merge.sas").read_text()
SETUP, JOB = PROGRAM.split("data work.d02out;", 1)
JOB = "data work.d02out;" + JOB
LIMIT = "options memsize=256k;\n"
# SAS OnDemand 9.04.01M9P06052025. Keep the log markers in order,
# including the one prefix read when both inputs are empty.
REFERENCE = """D02 M 1 . Z 1 2 rm 1 1 0 1 1 1 1 0
D02 M 2 A Z . 3 ra 0 1 0 1 1 1 1 0
D02 M 3 1 B 11 101 red 1 1 0 1 0 1 0 0
D02 M 4 1 B 12 102 blu 1 1 0 0 0 0 0 0
D02 M 5 1 B 12 103 1 1 0 0 0 0 1 0
D02 M 6 1 A 13 . l3 1 0 0 0 1 1 1 0
D02 M 7 2 C 21 201 gol 1 1 0 1 0 1 0 0
D02 M 8 2 C 22 201 l5 1 1 0 0 0 0 0 0
D02 M 9 2 C 23 201 l6 1 1 0 0 1 0 1 0
D02 M 10 3 A . 301 sol 0 1 0 1 0 1 0 0
D02 M 11 3 A . 302 sol 0 1 0 0 1 0 1 0
D02 M 12 4 K 41 . l7 1 0 0 1 1 1 1 1
D02 H 1 . Z 1 2 rm 1 1 0
D02 H 2 A Z . 3 ra 0 1 0
D02 H 3 1 B 11 101 red 1 1 0
D02 H 4 1 B 12 102 blu 1 1 0
D02 H 5 1 B 99 103 1 1 0
D02 H 6 1 A 13 . l3 1 0 0
D02 H 7 2 C 21 201 gol 1 1 0
D02 H 8 2 C 22 88 l5 1 1 0
D02 H 9 2 C 23 88 l6 1 1 0
D02 H 10 3 A . 301 sol 0 1 0
D02 H 11 3 A 99 302 sol 0 1 0
D02 H 12 4 K 41 . l7 1 0 1
D02 W 1 1 B 12 101 red 1 1 1 0 1 0 0
D02 W 2 1 B 12 102 blu 1 1 0 0 0 0 0
D02 W 3 1 B 12 103 1 1 0 0 0 1 0
D02 W 4 1 A 13 . l3 1 0 0 1 1 1 0
D02 W 5 2 C 21 201 gol 1 1 1 0 1 0 0
D02 W 6 2 C 22 201 l5 1 1 0 1 0 1 1
D02 S 1 . Z 1 0
D02 S 2 A Z 1 0
D02 S 3 1 B 1 0
D02 S 4 1 B 1 0
D02 S 5 1 B 1 0
D02 S 6 1 A 1 0
D02 S 7 2 C 1 0
D02 S 8 2 C 1 0
D02 S 9 2 C 1 0
D02 S 10 3 A 1 0
D02 S 11 3 A 1 0
D02 S 12 4 K 1 1
D02 F 1 1 B 11 101 1 1 1 0 0
D02 F 2 1 B 12 102 1 1 0 0 0
D02 F 3 1 B 12 103 0 1 0 1 0
D02 F 4 1 A 13 . 1 0 1 1 0
D02 F 5 2 C 21 201 1 1 1 0 0
D02 F 6 2 C 22 201 1 0 0 0 0
D02 F 7 2 C 23 201 1 0 0 1 1
D02 E 1
D02 R 1 . Z 1 1 0 0
D02 R 2 1 B 11 1 0 0
D02 R 3 1 B 12 1 0 0
D02 R 4 1 A 13 0 1 0
D02 R 5 2 C 21 0 1 0
D02 R 6 2 C 22 0 1 0
D02 R 7 2 C 23 0 1 0
D02 R 8 4 K 41 0 1 1""".splitlines()


# Same SAS release, without BY. The missing tag on M 2 and W 1
# overwrites a nonblank tag from the first input.
POSITIONAL = """D02P M 1 31 9 r1 . 1 1 0 0
D02P M 2 11 8 . 1 1 0 0
D02P M 3 21 . more . 1 0 0 0
D02P M 4 41 . tail . 1 0 0 1
D02P R 1 31 9 long 1 1 0
D02P R 2 11 8 left 1 1 0
D02P R 3 21 . more 1 0 0
D02P R 4 41 . tail 1 0 1
D02P W 1 21 8 1 1 0
D02P W 2 41 . tail 1 0 1
D02P S 1 11 1 0
D02P S 2 21 1 0
D02P S 3 41 1 1
D02P P 1""".splitlines()


def native(program):
    for name in ("d02l", "d02r", "d02e", "d02pa", "d02pb", "d02pe"):
        program = program.replace("work." + name, "o." + name)
    return program


def reference(root, exe):
    run(root, exe, native(SETUP))
    for program, strict in ((PROGRAM, False), (SETUP + LIMIT + JOB, True),
                            (LIMIT + native(JOB), True)):
        _, _, log = run(root, exe, program, strict=strict)
        rows = [" ".join(s.split()) for s in log.splitlines()
                if s.startswith("D02 ") and "VERSION" not in s]
        if rows != REFERENCE or (strict and log.count("scan=merge ") != 7):
            raise ValueError(log)
        note = "NOTE: MERGE statement has more than one data set with repeats of BY values."
        if log.count(note) != 4:
            raise ValueError(log)
        sections = log.split(note)
        for tag, section in zip(("M 12", "H 12", "S 12", "F 7"), sections):
            if f"D02 {tag} " not in section:
                raise ValueError(log)


def positional(root, exe):
    fixture = Path("tests/fixtures/stream_merge_position.sas").read_text()
    setup, start, rest = fixture.partition("data work.d02pout;")
    job = start + rest
    run(root, exe, native(setup))
    for program, strict in ((fixture, False), (setup + LIMIT + job, True),
                            (LIMIT + native(job), True)):
        _, _, log = run(root, exe, program, strict=strict)
        rows = [" ".join(s.split()) for s in log.splitlines()
                if s.startswith("D02P ") and "VERSION" not in s]
        if (rows != POSITIONAL or (strict and log.count("scan=merge ") != 5)
                or "repeats of BY values" in log):
            raise ValueError(log)


def repeated(root, exe):
    # Read separate windows from the same file and replace it only after
    # both scans finish. Verify the published table in a fresh process.
    job = """data o.d02l;
merge o.d02l(in=a obs=3) o.d02l(in=b firstobs=4) end=done;
by g descending k;
side=a+2*b;
final=done;
run;"""
    _, _, log = run(root, exe, LIMIT + job, strict=True)
    if "scan=merge " not in log or "sink=native rows=11 selected=8" not in log:
        raise ValueError(log)
    read = "data _null_;set o.d02l;put 'READ ' x side final;run;"
    _, _, log = run(root, exe, LIMIT + read, strict=True)
    rows = [s for s in log.splitlines() if s.startswith("READ ")]
    expected = [f"READ {x} {1 if i < 3 else 2} {int(i == 7)}"
                for i, x in enumerate((1, 11, 12, 13, 21, 22, 23, 41))]
    if rows != expected:
        raise ValueError(log)


def boundary(root, exe):
    run(root, exe, """data o.longleft;
length k $4 lv $20;
k='B';
do x=1 to 1025;
  lv='left';
  if x=1025 then lv='held';
  output;
end;
k='C'; x=1026; lv='other'; output;
run;
data o.longright;
length k $4;
k='A'; y=0; output;
k='B';
do y=1 to 2049;
  output;
end;
k='D'; y=2050; output;
run;""")
    job = """options memsize=128k;
data l; set o.longleft; run;
data combined;
merge l(in=a) o.longright(in=b) end=done;
by k;
i=_n_;
mask=a+2*b;
start=first.k;
finish=last.k;
final=done;
run;
data _null_;
set combined;
put 'ROW ' i k x y mask start finish final lv;
run;"""
    expected = [["1", "A", ".", "0", "2", "1", "1", "0"]]
    for y in range(1, 2050):
        expected.append([str(y + 1), "B", str(min(y, 1025)), str(y), "3", str(int(y == 1)),
                         str(int(y == 2049)), "0", "left" if y < 1025 else "held"])
    expected.extend([["2051", "C", "1026", ".", "1", "1", "1", "0", "other"],
                     ["2052", "D", ".", "2050", "2", "1", "1", "1"]])
    for kib in (128, 512):
        _, _, log = run(root, exe, job.replace("128k", f"{kib}k"), strict=True, kib=kib)
        rows = [s.split()[1:] for s in log.splitlines() if s.startswith("ROW ")]
        plan = next(s for s in log.splitlines() if "scan=merge " in s)
        counts = resource_counts(log)
        if (rows != expected or "rows=3077 selected=3077" not in plan or "output=2052" not in plan
                or "member=combined storage=disk" not in log):
            raise ValueError((kib, plan, log[:600]))
        if kib == 128 and ("member=l storage=disk" not in log
                           or counts["temp_written"] != 196992 or counts["temp_read"] != 196992):
            raise ValueError((plan, counts))
        print(plan, counts)


def positional_boundary(root, exe):
    # Reuse the boundary inputs. The shorter member runs out just after
    # row 1024. Validate every row after a round trip through disk WORK.
    job = """options memsize=128k;
data l; set o.longleft; run;
data paired;
merge l(in=a) o.longright(in=b) end=done;
i=_n_;
mask=a+2*b;
final=done;
run;
data _null_;
set paired;
put 'POS ' i k x y mask final lv;
run;"""
    expected = []
    for i in range(1, 2052):
        key = "A" if i == 1 else "D" if i == 2051 else "B"
        row = [str(i), key, str(i) if i <= 1026 else ".", str(i - 1),
               "3" if i <= 1026 else "2", str(int(i == 2051))]
        if i <= 1026:
            row.append("left" if i < 1025 else "held" if i == 1025 else "other")
        expected.append(row)
    for kib, storage in ((128, "disk"), (512, "memory")):
        _, _, log = run(root, exe, job.replace("128k", f"{kib}k"), strict=True, kib=kib)
        rows = [s.split()[1:] for s in log.splitlines() if s.startswith("POS ")]
        plan = next(s for s in log.splitlines() if "scan=merge " in s)
        if (rows != expected or "rows=3077 selected=3077" not in plan or "output=2051" not in plan
                or f"member=l storage={storage}" not in log or "member=paired storage=disk" not in log):
            raise ValueError((kib, plan, log[:600]))
        print(plan, resource_counts(log))


def constant_memory(root, exe):
    # A fixed short left member and a growing right input. Discard the
    # output so log and table size do not obscure cursor growth.
    for ordered in (True, False):
        peaks = []
        for n in (66, 514, 1026, 2050):
            job = f"""options memsize=128k;
data _null_;
merge o.longleft(obs=2 in=a) o.longright(obs={n}) end=done;
{"by k;" if ordered else ""}
if done then put 'TAIL ' _n_ x y a lv;
run;"""
            _, _, log = run(root, exe, job, strict=True, kib=128)
            stats = resource_counts(log)
            tail = [s.strip() for s in log.splitlines() if s.startswith("TAIL ")]
            expected = f"TAIL {n} 2 {n - 1} 1 left" if ordered else f"TAIL {n} . {n - 1} 0"
            if (tail != [expected] or "scan=merge " not in log
                    or stats["temp_written"] or stats["temp_read"]):
                raise ValueError(log)
            peaks.append(stats["operator_peak"])
        if not peaks[0] or max(peaks) != min(peaks):
            raise ValueError(f"Tracked peak changed with input length: {peaks}")
        kind = "ordered" if ordered else "positional"
        print(f"66 to 2050 {kind} rows held at {peaks[0]} tracked bytes with zero temporary I/O")


def generated(root, exe, seed):
    # Zip equal keys independently in three ordered inputs. The last
    # advancing input supplies the shared column, including missing values.
    rng = random.Random(seed)
    setup, groups = [], {}
    filtered = [[], [], []]
    for side in range(3):
        data = []
        for g in range(1, 8):
            for k in range(4, 0, -1):
                for j in range(rng.randrange(5)):
                    value = str(1000 * (side + 1) + 100 * g + 10 * k + j)
                    shared = rng.choice((value, value, "."))
                    take = rng.randrange(3)
                    data.append(f"{g} {k} {value} {shared} {take}")
                    if take:
                        group = groups.setdefault((g, k), [[], [], []])
                        group[side].append((value, shared))
                        filtered[side].append((g, k, value, shared))
        setup.append(f"data o.p{side};input g k v{side} z take;datalines;\n" +
                     "\n".join(data) + "\n;\nrun;\n")
    run(root, exe, "".join(setup))
    keys = sorted(groups, key=lambda p: (p[0], -p[1]))
    expected = []
    for ix, (g, k) in enumerate(keys):
        group = groups[g, k]
        mask = sum(1 << i for i, rows in enumerate(group) if rows)
        values = ["."] * 3
        size = max(map(len, group))
        for j in range(size):
            for side, rows in enumerate(group):
                if j < len(rows):
                    values[side], shared = rows[j]
            first = j == 0
            last = j == size - 1
            flags = (first and (ix == 0 or keys[ix-1][0] != g),
                     last and (ix+1 == len(keys) or keys[ix+1][0] != g),
                     first, last, last and ix+1 == len(keys))
            expected.append([str(g), str(k), *values, shared, str(mask), *(str(int(f)) for f in flags)])
    job = """data _null_;
merge o.p0(in=a) o.p1(in=b) o.p2(in=c) end=done;
by g descending k;
where take>0;
mask=a+2*b+4*c;
put 'GEN ' g k v0 v1 v2 z mask first.g last.g first.k last.k done;
run;"""
    for mode in ("", LIMIT):
        _, _, log = run(root, exe, mode + job, strict=bool(mode))
        rows = [s.split()[1:] for s in log.splitlines() if s.startswith("GEN ")]
        if rows != expected or (mode and "scan=merge " not in log):
            raise ValueError((seed, mode, log[:650]))
    # Pair the same filtered streams by position, independent of keys.
    paired = []
    for triple in zip_longest(*filtered):
        values = [item[2] if item else "." for item in triple]
        g, k, _, shared = next(item for item in reversed(triple) if item)
        mask = sum(1 << i for i, item in enumerate(triple) if item)
        paired.append([str(g), str(k), *values, shared, str(mask), "0"])
    if paired:
        paired[-1][-1] = "1"
    job = """data _null_;
merge o.p0(in=a) o.p1(in=b) o.p2(in=c) end=done;
where take>0;
mask=a+2*b+4*c;
put 'PAIR ' g k v0 v1 v2 z mask done;
run;"""
    for mode in ("", LIMIT):
        _, _, log = run(root, exe, mode + job, strict=bool(mode))
        rows = [s.split()[1:] for s in log.splitlines() if s.startswith("PAIR ")]
        if rows != paired or (mode and "scan=merge " not in log):
            raise ValueError((seed, mode, log[:650]))
    return len(expected), len(paired)


def failure(root, exe):
    run(root, exe, """data o.old; id=77;run;
data o.bad;
length k $4;
k='B';
do y=1 to 1100; output; end;
k='A'; output;
run;""")
    dest = root / "old.sas7bdat"
    before = dest.read_bytes()
    for kib, body, message in (
        (128, "merge o.longleft o.bad; by k; if _n_=1090 then put 'LATE';",
         "LATE\nERROR: BY variables are not properly sorted"),
        (128, "merge o.longleft o.bad; by x;", "BY variable x is not on input data set"),
        (128, "merge o.longleft o.bad; by notsorted k;", "BY NOTSORTED is not valid"),
        (48, "merge o.longleft o.longright; by k;", "MEMSIZE=49152 is too small"),
        (48, "merge o.longleft o.longright;", "MEMSIZE=49152 is too small"),
    ):
        job = f"options memsize={kib}k; data o.old; {body} run;"
        _, _, log = run(root, exe, job, strict=True, kib=kib, status=1)
        if message not in log or dest.read_bytes() != before or log.count('ERROR') != 1:
            raise ValueError(log[:700])
    run(root, exe, LIMIT + "data o.old;merge o.longleft o.longright;set o.longleft;run;",
        strict=True, refusal=("data", "ineligible_step"))
    if dest.read_bytes() != before:
        raise ValueError("Declined MERGE replaced the target")
    # Keep the descriptor and first pages intact. The late read must fail
    # even though one input has already run out and output is staged.
    member = root / "longright.sas7bdat"
    data = bytearray(member.read_bytes())
    last = len(data) - int.from_bytes(data[204:208], "little")
    if data[last+32:last+34] != b"\x00\x01":
        raise ValueError("Expected a final DATA page")
    data[last+34:last+36] = b"\x00\x00"
    member.write_bytes(data)
    job = """options memsize=128k;
data o.old;
merge o.longleft o.longright;
if _n_=1100 then put 'PAST LEFT';
run;"""
    _, _, log = run(root, exe, job, strict=True, kib=128, status=1)
    if "PAST LEFT" not in log or "(Damaged)" not in log or dest.read_bytes() != before:
        raise ValueError(log)


def check(exe, seed=3317):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        root = Path(tmp)
        reference(root, exe)
        positional(root, exe)
        repeated(root, exe)
        boundary(root, exe)
        positional_boundary(root, exe)
        constant_memory(root, exe)
        ordered, paired = generated(root, exe, seed)
        failure(root, exe)
    print(f"MERGE matched SAS, disk WORK, {ordered} ordered and {paired} positional "
          f"three-input rows (seed={seed}) and failure checks")


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
