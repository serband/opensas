"""Compare SET POINT= and KEY= with SAS 9.4 M9, including disk-backed indexes."""
from pathlib import Path
import random
import tempfile

from check_settings import run
from engine_verify import resource_counts


PROGRAM = Path("tests/fixtures/stream_direct.sas").read_text()
SETUP, JOB = PROGRAM.split("data _null_;", 1)
JOB = "data _null_;" + JOB
LIMIT = "options memsize=256k;\n"
# SAS OnDemand 9.04.01M9P06052025. Keep the supplied probe order, including
# the retained payload after a miss and the pre-existing _ERROR_ on E 1.
EXPECTED = """D04 K0 1 2 A 20 0 0
D04 K0 2 2 A 21 0 0
D04 K0 3 2 A 21 1230015 1
D04 K0 4 2 A 21 1230015 1
D04 K0 5 8 A 21 1230015 1
D04 K0 6 2 A 20 0 0
D04 K0 7 1 B 11 0 0
D04 K0 8 . Z 77 0 0
D04 K1 1 2 A 20 0 0
D04 K1 2 2 A 20 0 0
D04 K1 3 2 A 20 0 0
D04 K1 4 2 A 20 0 0
D04 K1 5 8 A 20 1230015 1
D04 K1 6 2 A 20 0 0
D04 K1 7 1 B 11 0 0
D04 K1 8 . Z 77 0 0
D04 K2 1 2 A 20 0 0
D04 K2 2 2 A 21 0 0
D04 K2 3 2 A 21 1230015 1
D04 K2 4 2 A 21 1230015 1
D04 K2 5 8 A 21 1230015 1
D04 K2 6 2 A 20 0 0
D04 K2 7 1 B 11 0 0
D04 K2 8 . Z 77 0 0
D04 K3 1 2 A 20 0 0
D04 K3 2 2 A 20 0 0
D04 K3 3 2 A 21 0 0
D04 K3 4 2 A 21 1230015 1
D04 K3 5 8 A 21 1230015 1
D04 K3 6 2 A 20 0 0
D04 K3 7 1 B 11 0 0
D04 K3 8 . Z 77 0 0
D04 P 1 4 4 . Z 77 0
D04 P 2 2 4 1 B 11 0
D04 P 3 2 4 1 B 11 0
D04 P 4 0 4 2 A 11 1
D04 P 5 5 4 8 A 11 1
D04 P 6 1 4 2 A 20 0
D04 P 7 3 4 2 A 21 0
D04 P 8 . 4 . Z 21 1
D04 R 8 8 . Z 77 0
D04 R 7 8 2 A 21 0
D04 R 6 8 1 B 11 0
D04 R 5 8 2 A 20 0
D04 R 4 8 . Z 77 0
D04 R 3 8 2 A 21 0
D04 R 2 8 1 B 11 0
D04 R 1 8 2 A 20 0
D04 L 1 2 20 0 0
D04 L 2 2 21 0 0
D04 L 3 2 21 1230015 1
D04 L 4 2 21 1230015 1
D04 L 5 2 21 1230015 1
D04 E 1 4 2 20 0 1
D04 E 2 4 2 21 0 0
D04 E 3 4 2 21 1230015 1
D04 E 4 4 2 21 1230015 1
D04 E 5 4 8 21 1230015 1
D04 E 6 4 2 20 0 0
D04 E 7 4 1 11 0 0
D04 E 8 4 . 77 0 0
D04 F 1.9 20 0 0
D04 F 2.9 11 0 0
D04 F 3.9 21 0 0
D04 F 4.9 77 0 0
D04 I 1 2 20 0 8 4 1 0 0 0
D04 I 2 2 20 0 8 4 1 0 0 0
D04 I 3 2 21 0 8 4 1 0 0 0
D04 I 4 2 21 0 8 4 0 0 1230015 1
D04 I 5 8 21 0 8 4 0 0 1230015 1
D04 I 6 2 20 0 8 4 1 0 0 0
D04 I 7 1 11 0 8 4 1 0 0 0
D04 I 8 . 77 0 8 4 1 1 0 0
D04 SAVED g=A k=2 p=4 val=20 _ERROR_=0 _N_=1
D04 T 1 4 77 1 0 0
D04 T 2 2 11 1 0 0
D04 T 3 2 11 1 0 0
D04 T 4 0 11 1 0 1
D04 T 5 5 11 1 0 1
D04 T 6 1 20 1 0 0
D04 T 7 3 21 1 0 0
D04 T 8 . 21 1 0 1
D04 W 0 . 4 0 1
D04 W 1 20 4 0 0
D04 W 2 11 4 0 0
D04 W 3 21 4 0 0
D04 W 4 77 4 0 0
D04 W 5 77 4 0 1
D04 Z 1 2 20 0 0
D04 Z 2 2 21 0 0
D04 Z 3 2 21 1230015 1
D04 A 2 20
D04 A 2 21
D04 B 0 . 0 0 1
D04 B 1 20 1 0 0
D04 B 2 11 1 0 0
D04 B 3 21 1 0 0
D04 B 4 77 1 0 0
D04 B 5 20 0 1 0
D04 B 6 11 0 1 0
D04 B 7 21 0 1 0
D04 B 8 77 0 1 0
D04 B 9 77 0 1 1
D04 C 1 2 20 1 0 0 0
D04 C 2 2 21 1 0 0 0
D04 C 3 2 21 0 0 1230015 1
D04 C 4 2 21 0 0 1230015 1
D04 C 5 8 21 0 0 1230015 1
D04 C 6 2 20 1 0 0 0
D04 C 7 1 11 1 0 0 0
D04 C 8 . 77 1 0 0 0""".splitlines()


def reference(root, exe):
    run(root, exe, SETUP.replace("work.", "o."))
    for program, strict in ((PROGRAM, False), (SETUP + LIMIT + JOB, True),
                            (LIMIT + JOB.replace("work.", "o."), True)):
        _, _, log = run(root, exe, program, strict=strict)
        rows = [" ".join(s.split()) for s in log.splitlines() if s.startswith("D04 ")]
        if rows != EXPECTED or log.count("invalid observation number") != 10:
            raise ValueError(log)
        if strict and (log.count("scan=key ") != 9 or log.count("scan=point ") != 6):
            raise ValueError(log)
    for mode in ("", LIMIT):
        _, _, log = run(root, exe, mode + "data _null_;set o.d04drv;set o.d04lk key=val;stop;run;",
                        strict=bool(mode), status=1)
        if "does not contain the index specified by the KEY= option, val." not in log:
            raise ValueError(log)


def first_miss(root, exe):
    # A miss before any row is loaded must not replace the descriptor's
    # NOBS= count with an uninitialized helper variable.
    run(root, exe, "data o.empty(index=(k));set o.d04lk(obs=0);run;")
    job = """data _null_;k=1;set o.empty key=k nobs=n;
put 'X ' n val _iorc_ _error_;_error_=0;stop;run;
data _null_;k=8;set o.d04lk key=k nobs=n;
put 'X ' n val _iorc_ _error_;_error_=0;stop;run;
data _null_;j=0;set o.d04lk point=j nobs=n;
put 'X ' n val _iorc_ _error_;_error_=0;stop;run;
data _null_;set o.d04drv;if p=2 then set o.d04lk key=k;
if p=2 then put 'X ' k val _iorc_ _error_;run;"""
    expected = ["X 0 . 1230015 1", "X 4 . 1230015 1", "X 4 . 0 1",
                "X 2 20 0 0", "X 2 21 0 0"]
    for mode in ("", LIMIT):
        _, _, log = run(root, exe, mode + job, strict=bool(mode))
        if [s for s in log.splitlines() if s.startswith("X ")] != expected:
            raise ValueError(log)


def boundary(root, exe):
    # A few pages suffice to exercise a multi-run build, a long duplicate
    # range and a separate, independently advancing reader on the same table.
    run(root, exe, """data o.src;
length g $5;
do v=1 to 2049; k=mod(v,2); g='alpha'; output; end;
run;""")
    job = """data idx(index=(k));set o.src;run;
data results;
do i=1 to 1027;
k=1;set idx key=k;rc=_iorc_;_error_=0;output;
end;stop;run;
data _null_;set results;put 'K ' i k v g rc;run;
data _null_;
do j=n to 1 by -1;set idx point=j nobs=n;
if v ne j or g ne 'alpha' then put 'FAIL ' j v g;
end;stop;run;
data _null_;
do j=n to 1 by -1;set o.src point=j nobs=n;
if v ne j or g ne 'alpha' then put 'FAIL ' j v g;
end;stop;run;
data _null_;set idx nobs=m end=e;
p=m+1-_n_;set idx point=p nobs=n;
if n ne m or v ne p then put 'FAIL ' v p n m;
if e then put 'END ' v n m;run;"""
    expected = [f"K {i} 1 {min(2*i-1, 2049)} alpha {0 if i<=1025 else 1230015}"
                for i in range(1, 1028)]
    for kib, storage in ((128, "disk"), (1024, "memory")):
        _, _, log = run(root, exe, f"options memsize={kib}k;\n" + job, strict=True, kib=kib)
        rows = [s for s in log.splitlines() if s.startswith("K ")]
        counts = resource_counts(log)
        if (rows != expected or "FAIL " in log or "END 1 2049 2049" not in log
                or log.count("probes=2049 hits=2049") != 3 or "materialized" in log
                or f"member=idx storage={storage}" not in log
                or f"member=results storage={storage}" not in log
                or f"probes=1027 hits=1025 index_written={43029 if kib == 128 else 0}\n" not in log):
            raise ValueError((counts, log[:1600], log[-400:]))
        print(storage, counts)
    # The input, result and repeated failing observations all remain bounded.
    for table in ("idx", "o.src"):
        peaks = set()
        for n in (65, 513, 2049):
            body = f"""options memsize=128k;
data idx;set o.src;run;
data _null_;do j={n} to 1 by -1;
set {table} point=j;
if j=1 then put 'LAST ' v g;end;stop;run;"""
            _, _, log = run(root, exe, body, strict=True, kib=128)
            plans = [s for s in log.splitlines() if "scan=point " in s]
            if len(plans) != 1 or "LAST 1 alpha" not in log or f"probes={n} hits={n}" not in log:
                raise ValueError(log)
            peaks.add(int(plans[0].split("peak=")[1]))
        if len(peaks) != 1:
            raise ValueError((table, peaks))
        print(table, "reverse read peak", peaks.pop())
    run(root, exe, LIMIT + "data o.indexed(index=(k));set o.src;run;", strict=True)
    _, _, log = run(root, exe, LIMIT + """data _null_;
k=1;do until(_iorc_ ne 0);set o.indexed key=k;
if _iorc_=0 then put 'V ' v;end;_error_=0;stop;run;""", strict=True)
    if [s for s in log.splitlines() if s.startswith("V ")] != [f"V {v}" for v in range(1, 2050, 2)]:
        raise ValueError(log[-400:])
    run(root, exe, LIMIT + "data o.indexed; set o.indexed; run;", strict=True)
    _, _, log = run(root, exe, LIMIT + "data _null_;k=1;set o.indexed key=k;stop;run;",
                    strict=True, status=1)
    if "does not contain the index" not in log:
        raise ValueError(log)


def generated(root, exe, seed):
    rng = random.Random(seed)
    lookup = [(rng.choice("aAB"), rng.randrange(4), i) for i in range(1, 38)]
    probes = [(g, k, rng.randrange(6) == 0, rng.randrange(1, 38))
              for g, k in [rng.choice([(g, k) for g, k, _ in lookup] + [("Z", 5)])
                           for _ in range(35)] for _ in range(rng.randrange(1, 7))]
    setup = "data o.d(index=(pair=(g k)));length g $2;\n"
    setup += "".join(f"g='{g}';k={k};v={v};output;\n" for g, k, v in lookup)
    setup += "run;\ndata o.q;length g $2;\n"
    setup += "".join(f"g='{g}';k={k};r={int(r)};p={p};output;\n" for g, k, r, p in probes)
    run(root, exe, setup + "run;")
    job = """data keyed; set o.q;set o.d key=pair keyreset=r;
rc=_iorc_;err=_error_;_error_=0;run;
data _null_;set keyed;put 'Q ' g k v rc err;run;
data _null_;set o.q;set o.d point=p;put 'Q ' g k v;run;"""
    expected = []
    previous, payload = None, "."
    for g, k, reset, _ in probes:
        if reset or previous != (g, k):
            remaining = iter([v for x, y, v in lookup if (x, y) == (g, k)])
        previous = (g, k)
        value = next(remaining, None)
        if value is not None:
            payload = value
        status = "1230015 1" if value is None else "0 0"
        expected.append(f"Q {g} {k} {payload} {status}")
    for _, _, _, p in probes:
        g, k, v = lookup[p-1]
        expected.append(f"Q {g} {k} {v}")
    for mode in ("", LIMIT):
        _, _, log = run(root, exe, mode + job, strict=bool(mode))
        if [s for s in log.splitlines() if s.startswith("Q ")] != expected:
            raise ValueError((seed, log[:700], expected[:10]))
    return len(expected)


def recovery(root, exe):
    run(root, exe, "data o.old(index=(id));id=77;run;")
    files = [root / ("old." + suffix) for suffix in ("sas7bdat", "labels", "csv")]
    before = [f.read_bytes() for f in files]
    for statement in ("data o.old(index=(absent));set o.src;",
                      "data o.old(index=(k k));set o.src;",
                      "data o.old;set o.d04drv;set o.d04lk key=absent;"):
        _, _, log = run(root, exe, LIMIT + statement + "run;", strict=True, status=1)
        if "ERROR" not in log or before != [f.read_bytes() for f in files]:
            raise ValueError(log)

    # Damage only the final DATA page of this disposable file.
    path = root / "src.sas7bdat"
    data = bytearray(path.read_bytes())
    last = len(data) - int.from_bytes(data[204:208], "little")
    if data[last+32:last+34] != b"\x00\x01":
        raise ValueError("Expected a final DATA page")
    data[last+34:last+36] = b"\x00\x00"
    path.write_bytes(data)
    job = """data o.old;do j=1 to 2049;
set o.src point=j;if j=1000 then put 'PARTIAL ' v;output;end;stop;run;"""
    _, _, log = run(root, exe, LIMIT + job, strict=True, status=1)
    if "PARTIAL 1000" not in log or "(Damaged)" not in log or before != [f.read_bytes() for f in files]:
        raise ValueError(log)


def timing_case():
    # The previous CLI supports physical reads through ordinary execution.
    # Weight by the requested position so a sequential scan cannot pass.
    setup = """data o.src;do v=1 to 2049;output;end;run;"""
    job = """options memsize=128k;data _null_;
s=0;
do p=2049 to 1 by -1;
set o.src point=p;
s=s+v*p;
end;
put 'SUM ' s;
stop;run;"""
    return "point", setup, job, f"SUM {sum(i*i for i in range(1, 2050))}"


def check(exe, seed=3319):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as temp:
        root = Path(temp)
        reference(root, exe)
        first_miss(root, exe)
        boundary(root, exe)
        count = sum(generated(root, exe, seed + i) for i in range(8))
        recovery(root, exe)
    print(f"Direct SET matched {len(EXPECTED)} SAS lines, {count} generated rows per path (seed={seed}) and recovery")


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
