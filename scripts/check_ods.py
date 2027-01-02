"""Compare typed Summary output with SAS 9.4 M9 and force a small disk replay."""
from pathlib import Path
import random
import tempfile

from check_settings import LIMIT, SETUP as NINE_ROWS, run
from engine_verify import resource_counts

PROGRAM = Path("tests/fixtures/stream_ods.sas").read_text()
SETUP, OBJECTS = PROGRAM.split("ods exclude all;", 1)
NATIVE = "ods exclude all;" + OBJECTS.replace("work.oxsrc", "o.src")
EXPECTED = """XODS DEF Amt_N=3 Amt_Mean=3 Amt_StdDev=2 Amt_Min=1 Amt_Max=5
XODS CL grp=A NObs=2 VName_Amt=Amt Label_Amt=Amount Amt_Sum=4 Amt_Mean=2 Amt_N=2 Amt_NMiss=0 Amt_Min=1 Amt_Max=3
XODS Y grp=A VName_y=y Label_y= y_Sum=10 y_Mean=10 y_StdDev=. y_N=1 y_NMiss=1 y_Min=10 y_Max=10
XODS CL grp=B NObs=2 VName_Amt=Amt Label_Amt=Amount Amt_Sum=5 Amt_Mean=5 Amt_N=1 Amt_NMiss=1 Amt_Min=5 Amt_Max=5
XODS Y grp=B VName_y=y Label_y= y_Sum=20 y_Mean=20 y_StdDev=. y_N=1 y_NMiss=1 y_Min=20 y_Max=20
XODS CL grp=C NObs=1 VName_Amt=Amt Label_Amt=Amount Amt_Sum=. Amt_Mean=. Amt_N=0 Amt_NMiss=1 Amt_Min=. Amt_Max=.
XODS Y grp=C VName_y=y Label_y= y_Sum=. y_Mean=. y_StdDev=. y_N=0 y_NMiss=1 y_Min=. y_Max=.
XODS BY b=1 Amt_N=2 Amt_Sum=4
XODS BY b=2 Amt_N=1 Amt_Sum=5""".splitlines()


def markers(log):
    return [" ".join(line.split()) for line in log.splitlines() if line.startswith("XODS ")]


def reference(root, exe):
    # Original C11 SAS example. A second procedure must not reuse the request.
    _, listing, log = run(root, exe, NINE_ROWS + LIMIT + """ods exclude all;
ods output Summary=r;
proc means data=work.os11src sum; var id; run;
proc means data=work.os11src n; var id; run;
ods exclude none;
data _null_; set r; put 'XODS ' id_sum=; run;""")
    if (listing or markers(log) != ["XODS id_Sum=45"] or log.count("op=ods object=Summary") != 1
            or "scan=memory op=ods" not in log):
        raise ValueError(log)
    run(root, exe, SETUP.replace("work.oxsrc", "o.src"))
    _, listing, log = run(root, exe, PROGRAM)
    if markers(log) != EXPECTED or listing:
        raise ValueError(log)
    _, listing, log = run(root, exe, LIMIT + NATIVE.split("ods output Summary=work.oxby;")[0], strict=True)
    if markers(log) != EXPECTED[:-2] or listing or log.count("op=ods object=Summary") != 2:
        raise ValueError(log)
    _, listing, log = run(root, exe, "ods trace on;\n" + NATIVE + "ods trace off;")
    if (listing or markers(log) != EXPECTED or log.count("base.summary") != 4
            or "Means.Summary" not in log or "Summary.ByGroup1.Summary" not in log
            or "Summary.ByGroup2.Summary" not in log):
        raise ValueError(log)
    print("Summary default, CLASS, BY, missing measurements and TRACE match SAS 9.4 M9")


def display(root, exe):
    # MAXDEC changes display only. Duplicate keywords leave a single column.
    program = """title 'Study'; footnote 'End';
ods select Summary;
ods output Summary=cap;
proc means data=o.src n mean std n maxdec=2; var b y; run;
data _null_; set cap; put 'XODS ' (_all_)(=);
 if missing(y_StdDev) or abs(y_StdDev-sqrt(50))>1e-12 then put 'XODS WRONG';
run;"""
    _, listing, log = run(root, exe, program)
    expected = ["XODS VName_b=b b_N=5 b_Mean=1.40 b_StdDev=0.55 VName_y=y y_N=2 y_Mean=15.00 y_StdDev=7.07"]
    if markers(log) != expected or "Study" not in listing or "End" not in listing:
        raise ValueError((listing, log))
    _, bounded, log = run(root, exe, LIMIT + program, strict=True)
    if listing != bounded or markers(log) != expected or "group=overall" not in log:
        raise ValueError((bounded, log))
    _, listing, log = run(root, exe, LIMIT + """ods exclude Means.Summary;
ods output Summary=cap;
proc means data=o.src nonobs n sum; class grp; var Amt; run;
data _null_; set cap; put 'XODS ' (_all_)(=); run;""", strict=True)
    if listing or markers(log) != ["XODS grp=A Amt_N=2 Amt_Sum=4", "XODS grp=B Amt_N=1 Amt_Sum=5",
                                   "XODS grp=C Amt_N=0 Amt_Sum=."]:
        raise ValueError(log)
    print("Visible reports, path exclusions, NONOBS, duplicate keywords and unrounded MAXDEC cells matched")


def keys(root, exe):
    program = """ods exclude all;
ods output Summary=cap;
proc summary data=o.src print sum; class b grp; var Amt; run;
data _null_; set cap; put 'XODS ' b= grp= NObs= Amt_Sum=; run;"""
    full = ["XODS b=1 grp=A NObs=2 Amt_Sum=4", "XODS b=1 grp=B NObs=1 Amt_Sum=.",
            "XODS b=2 grp=B NObs=1 Amt_Sum=5", "XODS b=2 grp=C NObs=1 Amt_Sum=."]
    _, _, log = run(root, exe, LIMIT + program, strict=True)
    if markers(log) != full:
        raise ValueError(log)
    _, _, log = run(root, exe, program.replace("var Amt;", "ways 0 1 2; var Amt;"))
    if markers(log) != ["XODS b=. grp= NObs=5 Amt_Sum=9", "XODS b=. grp=A NObs=2 Amt_Sum=4",
                        "XODS b=. grp=B NObs=2 Amt_Sum=5", "XODS b=. grp=C NObs=1 Amt_Sum=.",
                        "XODS b=1 grp= NObs=3 Amt_Sum=4", "XODS b=2 grp= NObs=2 Amt_Sum=5"] + full:
        raise ValueError(log)
    run(root, exe, "data o.keys; set o.src; if _n_=1 then b=.; if _n_=4 then grp=' '; run;")
    for opt, count in (("", 3), ("missing", 5)):
        case = program.replace("o.src print", f"o.keys print {opt}")
        _, _, ref = run(root, exe, case)
        _, _, log = run(root, exe, LIMIT + case, strict=True)
        if markers(log) != markers(ref) or len(markers(log)) != count:
            raise ValueError((ref, log))
    print("Mixed CLASS keys, missing key policy and all ten WAYS rows matched")


def metadata(root, exe):
    run(root, exe, LIMIT + """ods exclude all; ods output Summary=o.saved;
proc means data=o.src n mean std maxdec=2; class b grp; var Amt y; run;""", strict=True)
    # Reopen in another session to check the stored descriptor.
    _, _, log = run(root, exe, """data _null_;
 d=open("o.saved"); n=attrn(d,"nvars");
 do i=1 to n;
  nm=varname(d,i); fm=varfmt(d,i); lab=varlabel(d,i); len=varlen(d,i);
  put 'XODS ' nm= fm= lab= len=;
 end;
 c=close(d);
run;""")
    expected = ["XODS nm=b fm=BEST12. lab= len=8", "XODS nm=grp fm= lab=Category len=3",
                "XODS nm=NObs fm=BEST1. lab=N Obs len=8"]
    for name, label_len in (("Amt", 6), ("y", 1)):
        expected.extend([f"XODS nm=VName_{name} fm= lab=Variable len={len(name)}",
                         f"XODS nm=Label_{name} fm= lab=Label len={label_len}",
                         f"XODS nm={name}_N fm=BEST1. lab=N len=8",
                         f"XODS nm={name}_Mean fm=12.2 lab=Mean len=8",
                         f"XODS nm={name}_StdDev fm=12.2 lab=Std Dev len=8"])
    if markers(log) != expected:
        raise ValueError(log)
    print("A fresh session read all 13 native column names, labels, lengths and formats")


def safety(root, exe):
    prefix = LIMIT + "ods exclude all; ods output Summary=o.cap;\n"
    job = "proc means data=o.src sum; var Amt; run;"
    read = "data _null_; set o.cap; put 'XODS ' Amt_Sum=; run;"
    _, _, log = run(root, exe, prefix + job + read, strict=True)
    if markers(log) != ["XODS Amt_Sum=9"] or "group=overall sink=native" not in log:
        raise ValueError(log)

    def saved():
        return {p.name: p.read_bytes() for p in root.iterdir() if p.name != "job.sas"}

    before = saved()
    for query, strict in ((job.replace("src", "src(obs=0)"), True),
                          (job.replace("sum;", "noprint sum;"), False),
                          (job.replace("means", "summary"), False),
                          (job.replace("var", "where 1=0; var"), False)):
        _, listing, log = run(root, exe, prefix + query + read, strict=strict)
        if (listing or "Output 'Summary' was not created" not in log or saved() != before
                or markers(log) != ["XODS Amt_Sum=9"]):
            raise ValueError(log)
    for extra, reason in (("ways 1;", "ods_summary_syntax"), ("where b=1;", "ods_summary_syntax"),
                          ("output out=o.other sum=v;", "ods_summary_syntax"),
                          ("class grp / order=freq;", "ods_summary_syntax"), ("var unknown;", "ods_summary_schema")):
        query = job.replace("var Amt;", extra if extra.startswith("var") else extra + " var Amt;")
        run(root, exe, prefix + query, strict=True, refusal=("means", reason))
        if saved() != before:
            raise ValueError(extra)
    print("Empty and silent requests and five strict refusals preserved the prior native member")


def combinations(root, exe, seed):
    # The independent M9 fixture above pins the report schema. Also compare
    # every streamable statistic with runMeans under different row ranges.
    rng = random.Random(seed)
    stats = "n nmiss sum mean std min max var stderr cv range css uss sumwgt t probt lclm uclm".split()
    source = ["ods exclude all;"]
    for i in range(18):
        rng.shuffle(stats)
        var = rng.choice(["Amt", "y", "Amt y"])
        keys = rng.choice(["", "class grp;", "class b grp;"])
        first = rng.randint(1, 3)
        last = rng.randint(first, 5)
        source.append(f"""ods output Summary=c{i};
proc means data=o.src(firstobs={first} obs={last}) {' '.join(stats)};
 {keys} var {var}; run;
data _null_; set c{i}; put 'XODS {i} ' (_all_)(=); run;""")
    job = "\n".join(source)
    _, _, ordinary = run(root, exe, job)
    _, _, bounded = run(root, exe, LIMIT + job, strict=True)

    def payload(log):
        return [line for line in log.splitlines() if not line.startswith("OPENSAS_")]

    if (payload(ordinary) != payload(bounded) or bounded.count("op=ods object=Summary") != 18
            or len(markers(bounded)) < 18):
        for left, right in zip(payload(ordinary), payload(bounded)):
            if left != right:
                raise ValueError((seed, left, right))
        raise ValueError((seed, bounded[:1000]))
    print(f"18 generated combinations of 18 statistics matched ordinary execution, seed={seed}")


def spill(root, exe):
    run(root, exe, "data o.many; do id=1 to 2200; g=mod(id-1,1100)+1; x=id; y=2*x; output; end; run;")
    program = """ods exclude all; ods output Summary=lots;
proc summary print data=o.many sum mean n nmiss min max std var stderr range;
 class g; var x y; run;
ods output close;
data _null_; set lots end=done;
 if g ne _n_ or NObs ne 2 or x_sum ne (2*g+1100) or y_mean ne 2*g+1100 or x_n ne 2 or x_nmiss ne 0 or y_min ne 2*g or y_max ne 2*g+2200 or abs(x_var-605000)>1e-7 or abs(x_stderr-550)>1e-7 or x_range ne 1100 then put 'XODS WRONG';
 if done then put 'XODS TOTAL ' g=;run;"""
    _, listing, log = run(root, exe, "options memsize=128k;\n" + program, strict=True, kib=128)
    counts = resource_counts(log)
    if (listing or markers(log) != ["XODS TOTAL g=1100"] or "group=sorted sink=work" not in log
            or "storage=disk rows=1100" not in log or "scan=work columns=24" not in log
            or "spill_write=0 " in log or not counts["temp_read"] or not counts["temp_written"]):
        raise ValueError(log)
    print(f"2,200 rows, 1,100 groups, 24 columns, sorted replay and disk WORK at 128 KiB, "
          f"operator peak {counts['operator_peak']} bytes")


def check(exe, seed=3312):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        root = Path(tmp)
        reference(root, exe)
        display(root, exe)
        keys(root, exe)
        metadata(root, exe)
        safety(root, exe)
        combinations(root, exe, seed)
        spill(root, exe)


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
