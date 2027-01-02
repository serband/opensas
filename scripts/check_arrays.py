"""Small DATA array checks against SAS M9 and independent Python calculations."""
from pathlib import Path
import random
import re
import tempfile

from check_settings import run
from engine_verify import resource_counts


PROGRAM = Path("tests/fixtures/stream_arrays.sas").read_text()
SETUP, BODY = PROGRAM.split("data d06wide(", 1)
BODY = "data d06wide(" + BODY
LIMIT = "options memsize=256k;\n"

# SAS OnDemand 9.04.01M9P06052025. Only the explicit D06 lines are compared.
EXPECTED = """D06 ACC 1 1 2 3 aa AB two 9
D06 ACC 2 5 2 9 bb AB CD 16
D06 ACC 3 5 10 18 AB EF CD 26
D06 ACC 4 15 21 30 CD EF GH 45
D06 W id=1 x1=2 x2=3 x3=4 code=ab s1=AB s2=two value=4 k=1 prev=aa total=9 _ERROR_=0 _N_=1
D06 W id=2 x1=6 x2=2 x3=8 code=cd s1=AB s2=CD value=8 k=2 prev=bb total=16 _ERROR_=0 _N_=2
D06 W id=3 x1=3 x2=11 x3=12 code=ef s1=EF s2=CD value=12 k=1 prev=AB total=26 _ERROR_=0 _N_=3
D06 W id=4 x1=14 x2=15 x3=16 code=gh s1=EF s2=GH value=16 k=2 prev=CD total=45 _ERROR_=0 _N_=4
D06 T 1 1 2
D06 T 1 3 4
D06 T 2 1 6
D06 T 2 3 8
D06 T 3 1 3
D06 T 3 3 12
D06 T 4 1 14
D06 T 4 3 16
D06 G 1 0 1 0 0 1 2
D06 G 2 0 1 2 4 1 2
D06 G 3 0 1 2 4 4 8
D06 G 4 0 1 6 12 4 8
D06 N 4 2 2 4 6
D06 N 4 4 8 . 12
D06 N 4 6 . 16 18
D06 N 4 8 20 22 24
D06 R 1 2 5 6
D06 R 2 4 5 6
D06 R 3 7 5 6
D06 R 4 11 5 6
D06 L 1 10 20 30
D06 L 3 10 20 30
D06 WIDTH 4
D06 P 1 7 8 9
D06 P 2 7 8 9
D06 P 3 7 8 9
D06 P 4 7 8 9
D06 S 2
D06 I 1 5 .
D06 I 2 5 7
D06 I 1 9 7
D06 U 1 1 2 3 4
D06 U 2 1 5 . 7
D06 U 3 1 . 9 10
D06 U 4 3 11 12 13
D06 CS 2 yy 4
D06 Q 1 1 7
D06 Q 2 1 7
D06 Q 3 1 7
D06 Q 4 1 7""".splitlines()


def reference(root, exe):
    run(root, exe, SETUP.replace("work.", "o."))
    native = re.sub(r"(?i)\b(?:work\.)?(d06(?:wide|tall|src|grid))\b", r"o.\1", BODY)
    for program, strict in ((PROGRAM, False), (SETUP + LIMIT + BODY, True), (LIMIT + native, True)):
        _, _, log = run(root, exe, program, strict=strict)
        rows = [s for s in log.splitlines() if s.startswith("D06 ")]
        warnings = [f"WARNING: Partial value initialization of the array {name}." for name in ("a", "z", "q")]
        if rows != EXPECTED or [s for s in log.splitlines() if s.startswith("WARNING:")] != warnings:
            raise ValueError((rows, log[-850:]))
        if strict and (log.count(" op=data ") != 14 or "rows=4 columns=11" not in log
                       or "rows=8 columns=3" not in log or "scan=cards " not in log):
            raise ValueError(log[:1600])

    # SAS stops on the failing write or PUT. A partially written log
    # line ends with the observation that caused the subscript error.
    for code, prefix in (("""data d06bad;
array t[2] _temporary_;
do i=1 to 3;
  t[i]=i;
  put 'D06 OK ' i;
  output;
end;
run;""", "OK"),
                         ("""data _null_;
array vals[2] vx vy (10 20);
do i=1 to 3;
put 'D06 SUB ' i vals[i];
end;
put 'D06 AFTER';
run;""", "SUB")):
        for limit in ("", LIMIT):
            _, _, log = run(root, exe, limit + code, strict=bool(limit), status=1)
            expected = (["D06 OK 1", "D06 OK 2"] if prefix == "OK" else
                        ["D06 SUB 1 10", "D06 SUB 2 20", "D06 SUB 3 vx=10 vy=20 i=3 _ERROR_=1 _N_=1"])
            if ("Array subscript 3 out of range" not in log
                    or [s for s in log.splitlines() if s.startswith("D06 ")] != expected):
                raise ValueError(log)


def generated(root, exe, seed):
    rng = random.Random(seed)
    lo = rng.randint(-3, 2)
    count = rng.randint(2, 5)
    hi = lo + count - 1
    data = [[rng.choice([None, rng.randint(-12, 15)]) for _ in range(count)] for _ in range(37)]
    setup = f"data o.gen;input id x1-x{count};datalines;\n"
    setup += "".join(f"{i} " + " ".join("." if v is None else str(v) for v in values) + "\n"
                     for i, values in enumerate(data, 1))
    run(root, exe, setup + ";\nrun;")
    job = f"""data rolled(keep=id j now running);
set o.gen;
array nums[{lo}:{hi}] x1-x{count};
array sums[{lo}:{hi}] _temporary_ ({count}*0);
do j=hbound(nums) to lbound(nums) by -1;
 if missing(nums[j]) then continue;
 sums[j]+nums[j];
 now=nums[j]+id;
 running=sums[j];
 output;
end;
run;
data _null_;set rolled;put 'G ' id j now running;run;"""
    totals = [0] * count
    expected = []
    for i, values in enumerate(data, 1):
        for p in reversed(range(count)):
            if values[p] is None:
                continue
            totals[p] += values[p]
            expected.append(f"G {i} {lo+p} {values[p]+i} {totals[p]}")
    for mode in ("", LIMIT):
        _, _, log = run(root, exe, mode + job, strict=bool(mode))
        rows = [s for s in log.splitlines() if s.startswith("G ")]
        if rows != expected:
            raise ValueError((seed, rows[:6], expected[:6]))
    return len(expected)


SOURCE = """data o.q;
length tag $4;
do id=1 to 2049;
if mod(id,2) then tag='alph';else tag='beta';
x1=id;x2=id*2;x3=-id;
output;
end;run;"""

ACCUMULATE = """data a(keep=id prior total first last);
set o.q(obs=SIZE);
array x[*] x1-x3;
array prev[3] $4 _temporary_ ('init' 'init' 'init');
array sums[-1:1] _temporary_ (0 0 0);
k=mod(id-1,3)+1;
prior=prev[k];
prev[k]=upcase(tag);
do i=1 to dim(x);
 sums[i-2]+x[i];
end;
total=sum(of sums[*]);
first=sums[-1];last=sums[1];
run;"""


def boundary(root, exe):
    run(root, exe, SOURCE)
    read = "\ndata _null_;set a;put 'R ' id prior total first last;run;"
    expected = []
    for i in range(1, 2050):
        prev = "init" if i <= 3 else ("BETA" if i % 2 else "ALPH")
        first = i*(i+1)//2
        expected.append(f"R {i} {prev} {2*first} {first} {-first}")
    peaks = []
    for kib, n in ((128, 65), (128, 513), (128, 2049), (1024, 2049)):
        program = f"options memsize={kib}k;\n" + ACCUMULATE.replace("SIZE", str(n)) + read
        _, _, log = run(root, exe, program, strict=True, kib=kib)
        rows = [s for s in log.splitlines() if s.startswith("R ")]
        stats = resource_counts(log)
        spill = kib == 128 and n > 65
        if (rows != expected[:n] or bool(stats["temp_written"]) != spill
                or ("member=a storage=disk" in log) != spill or stats["work_live"]
                or stats["temp_written"] != stats["temp_read"] or "materialized" in log):
            raise ValueError((stats, rows[-2:], expected[n-2:n], log[:475]))
        if kib == 128:
            peaks.append(stats["operator_peak"])
        print(f"{kib} KiB, {n} rows", stats)
    if max(peaks) - min(peaks) > 1024:
        raise ValueError(peaks)


def timing_case():
    job = """options memsize=128k;
data _null_;
set o.q end=e;
array x[3] x1-x3;
array sums[3] _temporary_ (0 0 0);
do i=1 to dim(x);
 sums[i]+x[i];
end;
if e then do;
 total=sum(of sums[*]);
 put 'SUM ' _n_ total;
end;run;"""
    return "arrays", SOURCE, job, f"SUM 2049 {2*sum(range(1, 2050))}"


def other_sources(root, exe):
    # Reread the same source through spilled WORK. More than one batch
    # contributes to the total even though no output table is needed.
    _, _, job, expected = timing_case()
    job = job.replace("set o.q", "set a").replace("data _null_;", "data a;set o.q;run;data _null_;")
    _, _, log = run(root, exe, job, strict=True, kib=128)
    if ("member=a storage=disk" not in log or "scan=work " not in log
            or [s for s in log.splitlines() if s.startswith("SUM ")] != [expected]):
        raise ValueError(log)

    (root / "records").write_text("1 5\n2 7\n1 9\n")
    job = """data _null_;
infile 'records' truncover;
array x[2] _temporary_;
input pos x[pos];
put 'R ' pos x[1] x[2];
run;
data _null_;
array x[3] x1-x3 (1 2 3);
do over x; x=x*2; end;
put 'R ' x1 x2 x3;
run;
data _null_;
array x[3] _temporary_ (5 2 4);
do i=1 to 3;
 p=x[i];set o.q point=p;
 put 'R ' id;
end;stop;run;
data _null_;
array t[2] $4 _temporary_ ('abcd' 'efgh');
do i=1 to 2049;
 j=mod(i,2)+1;t[j]=upcase(t[j]);
end;
put 'R ' t[1] t[2];run;
data loop;do i=1 to 7 by 2; if i ne 3 then output; end;run;
data _null_;set loop;put 'R ' i;run;"""
    rows = ["R 1 5 .", "R 2 5 7", "R 1 9 7", "R 2 4 6", "R 5", "R 2", "R 4", "R ABCD EFGH",
            "R 1", "R 5", "R 7"]
    for mode in ("", "options memsize=128k;"):
        _, _, log = run(root, exe, mode + job, strict=bool(mode), kib=128)
        if [s for s in log.splitlines() if s.startswith("R ")] != rows:
            raise ValueError(log)


def ordered(root, exe):
    run(root, exe, """data o.a; input id x y; datalines;
1 10 20
1 22 24
2 50 60
3 70 80
;
run;
data o.b; input id v; datalines;
1 5
1 6
1 7
3 8
;
run;
data o.base;input id x y;datalines;
1 2 3
2 4 5
;
run;""")
    job = """data _null_;
merge o.a o.b;
by id;
array z[2] x y;
array totals[2] _temporary_;
do j=1 to dim(z);
 if first.id then totals[j]=0;
 totals[j]+z[j];
end;
if last.id then put 'M ' id totals[1] totals[2] v;
run;
data _null_;
update o.base o.a;
by id;
array xys[2] x y;
do p=1 to 2;xys[p]=xys[p]+p;end;
if last.id then put 'U ' id x y;run;
data _null_; set o.a;
array pair[2] x y;
do i=1 to 2;
 lastvalue=lag(pair[i]);
 put 'L ' id i lastvalue;
end;run;"""
    # The third duplicate holds the second row from A. LAG is one queue
    # for the expression site, shared by both loop iterations.
    expected = ["M 1 54 68 7", "M 2 50 60 .", "M 3 70 80 8",
                "U 1 23 26", "U 2 51 62", "U 3 71 82",
                "L 1 1 .", "L 1 2 10", "L 1 1 20", "L 1 2 22",
                "L 2 1 24", "L 2 2 50", "L 3 1 60", "L 3 2 70"]
    for mode in ("", "options memsize=128k;"):
        _, _, log = run(root, exe, mode + job, strict=bool(mode), kib=128)
        if [s for s in log.splitlines() if s.startswith(("M ", "U ", "L "))] != expected:
            raise ValueError(log)


def recovery(root, exe):
    run(root, exe, "data o.old; label id='saved'; id=7;run;")
    files = [root / f"old.{ext}" for ext in ("sas7bdat", "csv", "labels")]
    saved = [p.read_bytes() for p in files]
    job = """options memsize=128k;
data o.old w;
set o.q;
array grid[2,2] _temporary_;
c=2;
if id=1001 then c=3;
grid[1,c]=id;
output;
if id=1000 then put 'STAGED ' id;
run;"""
    _, _, log = run(root, exe, job, strict=True, kib=128, status=1)
    if ("STAGED 1000" not in log or "Array subscript 3 out of range" not in log
            or not resource_counts(log)["temp_written"] or "OPENSAS_OUTPUT" in log
            or saved != [p.read_bytes() for p in files]):
        raise ValueError(log)
    # Check the index before converting it to a machine integer.
    for body, message in (("i=.;v=x[i];", "out of range"),
                          ("i=1e99;v=x[i];", "out of range"),
                          ("do i=1 to 5 by 0;x[1]=i;end;", "zero increment")):
        for mode in ("", LIMIT):
            job = mode + "data _null_;array x[2] _temporary_;" + body + "put 'AFTER';run;"
            _, _, log = run(root, exe, job, strict=bool(mode), status=1)
            if message not in log or "AFTER" in log:
                raise ValueError(log)

    # Invalid internal calls are never admitted. The ordinary evaluator
    # must also report the malformed arguments safely.
    job = "data _null_;array x[2] _temporary_;v=__dimchk();run;"
    run(root, exe, LIMIT + job, strict=True, refusal=("data", "ineligible_step"))
    _, _, log = run(root, exe, job, status=1)
    if "Malformed array dimension check" not in log:
        raise ValueError(log)


def check(exe, seed=3321):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        root = Path(tmp)
        reference(root, exe)
        count = sum(generated(root, exe, seed+i) for i in range(8))
        boundary(root, exe)
        other_sources(root, exe)
        ordered(root, exe)
        recovery(root, exe)
    print(f"ARRAY matched {len(EXPECTED)} SAS markers, {count} generated rows per path (seed={seed}) and recovery")


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
