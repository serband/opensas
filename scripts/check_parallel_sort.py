"""Check stable PROC SORT order and the cost of a real helper under MEMSIZE."""
from pathlib import Path
import tempfile

from check_settings import run
from engine_verify import resource_counts

PROGRAM = Path("tests/fixtures/stream_parallel_sort.sas").read_text()
# SAS OnDemand 9.04.01M9P06052025 confirmed all three lists in encounter order.
ORDER = [4, 8, 17, 16, 2, 7, 6, 10, 13, 14, 1, 5, 15, 3, 11, 9, 12]
UNIQUE = [4, 16, 2, 6, 13, 1, 3, 9]
REPEATED = [14, 7, 8, 1, 2, 9, 10, 3, 4, 11, 12, 5, 6, 13]
ROWS = 16387


def check_ids(log, name, expected):
    values = [int(line.split()[-1]) for line in log.splitlines() if line.startswith(f"C12 {name} ")]
    if values != expected:
        differing = next((i for i, pair in enumerate(zip(values, expected)) if pair[0] != pair[1]),
                         min(len(values), len(expected)))
        raise ValueError(f"{name} at {differing}: {values[differing:differing+5]} vs {expected[differing:differing+5]}")


def small(root, exe):
    source, body = PROGRAM.replace("work.c12src", "o.small").split("proc sort", 1)
    tiny, big = body.split("data work.c12big;", 1)
    more, sort = big.replace("work.c12big", "o.big").split("proc sort", 1)
    run(root, exe, source + "data o.big;" + more)
    job = "options memsize=128k;proc sort" + tiny + "options memsize=1m;proc sort" + sort
    for program, strict in ((PROGRAM, False), (job, True)):
        _, _, log = run(root, exe, program, strict=strict, kib=1024)
        for label, order in (("S", ORDER), ("T", ORDER), ("U", UNIQUE), ("V", REPEATED)):
            check_ids(log, label, order)
        if strict and (log.count("workers=1 parallel_runs=0 worker_bytes=0") != 3
                       or "workers=2 parallel_runs=1" not in log):
            raise ValueError(log[:1200])
    print("17 mixed rows and 2,049 repeated keys kept the expected 8 and 14 survivors")


def generated(root, exe, seed):
    # Key codes 0..2 map in order to ._, . and .A. Keep the generated file
    # small and make spill a consequence of the budget rather than row count.
    seed %= 10007
    run(root, exe, f"""data o.src;
length g $2;
do id=1 to {ROWS};
  k=mod(13*id+{seed},11);
  if k=0 then k=._; else if k=1 then k=.; else if k=2 then k=.A;
  g=ifc(mod(id,2)=0,'B','A');
  output;
end;
run;
data o.dest; id=0; run;""")

    def key(i):
        return ((13 * i + seed) % 11, i % 2)

    expected = sorted(range(1, ROWS + 1), key=key)
    first = [v for i, v in enumerate(expected) if i == 0 or key(expected[i-1]) != key(v)]
    for unique in (False, True):
        for kib, hint, workers, spill in (
            (128, "threads", 1, True),
            (896, "", 1, True),
            (896, "nothreads", 1, True),
            (896, "threads", 2, True),
            (896, "threads", 2, True),
            (2048, "threads", 2, False),
        ):
            code = f"""options memsize={kib}k;
proc sort data=o.src out=w(keep=id) equals {hint} {'nodupkey' if unique else ''};
by k descending g;
run;
data _null_; set w; put 'C12 R ' id; run;"""
            _, _, log = run(root, exe, code, strict=True, kib=kib)
            check_ids(log, "R", first if unique else expected)
            plan = next(line for line in log.splitlines() if " op=sort " in line)
            fields = dict(field.split("=") for field in plan.split()[1:])
            peak = int(fields["peak"])
            charged = int(fields["worker_bytes"])
            passes = int(fields["passes"])
            parallel = int(fields["parallel_runs"])
            if (int(fields["workers"]) != workers or bool(parallel) != (workers == 2)
                    or (workers == 2 and (parallel < (2 if spill else 1) or not 0 < charged < peak))
                    or (workers == 1 and charged) or peak > kib * 1024
                    or resource_counts(log)["operator_peak"] < peak
                    or bool(passes) != spill or (kib == 128 and passes < 2)
                    or int(fields["spill_write"]) != ROWS * 18 * passes
                    or fields["spill_write"] != fields["spill_read"]):
                raise ValueError(plan)
            if not unique and hint == "threads":
                print(f"seed={seed} {kib} KiB workers={workers} helper bytes={charged} "
                      f"operator peak={peak} parallel runs={parallel} merge passes={passes}")

    # Replace an existing native destination. Read it in an independent process.
    _, _, log = run(root, exe, """options memsize=1m;
proc sort data=o.src out=o.dest threads equals nodupkey; by k descending g; run;""", strict=True, kib=1024)
    if "workers=2" not in log or "sink=native" not in log:
        raise ValueError(log[:1100])
    _, _, log = run(root, exe, "options memsize=128k;data _null_; set o.dest; put 'C12 N ' id; run;",
                    strict=True, kib=128)
    check_ids(log, "N", first)
    print(f"All {ROWS} ordinals and {len(first)} NODUPKEY survivors matched, including native replacement")


def check(exe, seed=3314):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        root = Path(tmp)
        small(root, exe)
        generated(root, exe, seed)


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
