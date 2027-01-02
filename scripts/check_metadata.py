"""Check metadata against SAS 9.4 M9, reopening native and transport files."""
from pathlib import Path
import random
import tempfile

from engine_verify import execute, resource_counts


FIXTURE = Path(__file__).resolve().parents[1] / "tests/fixtures/stream_metadata.sas"
PROGRAM = FIXTURE.read_text()
SETUP, SORTS = PROGRAM.split("proc sort", 1)
VIEW = "%macro view" + PROGRAM.split("%macro view", 1)[1].split("%mend;", 1)[0] + "%mend;\n"
ROWS = PROGRAM[PROGRAM.index('data _null_; set work.os10sort;'):]
LIMIT = "options memsize=128k;\n"
RESET = "options memsize=max;\n"

# OPEN and CONTENTS markers from SAS OnDemand 9.04.01M9P06052025.
GROUP = "f=$CHAR12. i=$CHAR12. w=12 l=Café name"
ID = "f=Z4. i=4. w=4 l=Key"
AMOUNT = "f=DOLLAR10.2 i=COMMA8. w=8 l=Amount"
COLUMNS = {"grp": GROUP, "id": ID, "amt": AMOUNT}
ORDER = "grp DESCENDING id"
UTF8 = "utf-8 Unicode (UTF-8)"
VALUES = ["C10 ROW grp=A id=3 amt=6", "C10 ROW grp=A id=3 amt=5",
          "C10 ROW grp=A id=. amt=7", "C10 ROW grp=B id=2 amt=23"]


def descriptor(member, columns=COLUMNS, order=ORDER, label="Portfolio", encoding=UTF8):
    lines = [f"C10 MEM {member} l={label} enc={encoding} sort={order}"]
    for j, attrs in enumerate(columns.values(), 1):
        lines.append(f"C10 VAR j={j} {attrs}")
    keys = order.replace("DESCENDING ", "-").split()
    ranks = {key.lstrip("-"): -j if key.startswith("-") else j for j, key in enumerate(keys, 1)}
    for name in sorted(columns):
        lines.append(f"C10 KEY NAME={name} SORTED={1 if keys else '.'} SORTEDBY={ranks.get(name, '.')}")
    return lines


PROJECT = {"amt": AMOUNT, "num": ID, "code": GROUP}
PART = {"grp": GROUP, "amt": AMOUNT}
REFERENCE = (descriptor("work.os10sort") + descriptor("work.os10set", order="", label="")
             + descriptor("work.os10drop", PART, "grp")
             + descriptor("work.os10sql", PROJECT, "code DESCENDING num", "")
             + descriptor("work.os10part", PART, "grp", "") + VALUES)


def run(folder, exe, job, expected=(), plans=(), kib=128):
    log, _, _ = execute(folder, exe, "libname o '.';\n" + job, strict=True)
    lines = [" ".join(line.split()) for line in log.splitlines()
             if line.startswith("C10 ") and not line.startswith("C10 VERSION")]
    traces = [line for line in log.splitlines() if line.startswith("OPENSAS_PLAN ")]
    if ("fallback=" in log or "ERROR" in log or lines != list(expected)
            or len(traces) != len(plans) or any(plan not in line for plan, line in zip(plans, traces))
            or resource_counts(log)["operator_peak"] > kib * 1024):
        raise ValueError(f"expected {plans}, {list(expected)[:20]!r}\n{log[:3000]}")
    return log


def standalone(folder):
    # Keep only the newly generated native members in this private directory.
    for pattern in ("*.csv", "*.labels"):
        for file in folder.glob(pattern):
            file.unlink()


def native(folder, exe):
    run(folder, exe, PROGRAM, REFERENCE)
    run(folder, exe, SETUP.replace("work.os10src", "o.os10src"))
    standalone(folder)
    job = LIMIT + "proc sort" + SORTS.replace("work.os10src", "o.os10src")
    job = job.replace("%macro view", RESET + "%macro view")
    log = run(folder, exe, job, REFERENCE, ("op=sort", "op=data", "op=sort", "op=select", "op=select"))
    if "storage=memory rows=4" not in log:
        raise ValueError(log)
    print("Four rows and 31 OPEN and CONTENTS markers matched in ordinary and bounded WORK")

    for limit in ("", LIMIT):
        job = limit + """
proc sort data=o.os10src out=o.sorted; by grp descending id; run;
proc sort data=o.os10src out=o.ren(rename=(grp=tag id=num)); by grp descending id; run;
proc sort data=o.os10src out=o.lost(drop=grp); by grp descending id; run;
"""
        run(folder, exe, job, plans=("op=sort sink=native",) * 3 if limit else ())
        standalone(folder)
        job = VIEW + "%view(o.sorted)\n%view(o.ren)\n%view(o.lost)\n" + ROWS.replace("work.os10sort", "o.sorted")
        expected = (descriptor("o.sorted")
                    + descriptor("o.ren", {"tag": GROUP, "num": ID, "amt": AMOUNT}, "tag DESCENDING num")
                    + descriptor("o.lost", {"id": ID, "amt": AMOUNT}, "") + VALUES)
        run(folder, exe, job, expected)
    print("Standalone native members preserved, renamed and dropped keys in both modes")


def disk_work(folder, exe):
    # 640 packed rows occupy 17,920 bytes, just above the 16 KiB spool.
    setup = SETUP.replace("work.os10src", "o.repeat").replace(" grp='B'", " do j=1 to 160; grp='B'")
    run(folder, exe, setup.replace("run;", "end; drop j; run;"))
    standalone(folder)
    job = LIMIT + """
proc sort data=o.repeat out=work.os10sort; by grp descending id; run;
%let h=%sysfunc(open(work.os10sort));
%put C10 BEFORE %sysfunc(attrn(&h,NOBS)) %sysfunc(attrc(&h,SORTEDBY)) %sysfunc(varlen(&h,2)) %sysfunc(varfmt(&h,3));
%let rc=%sysfunc(close(&h));
proc sql; create table o.project as select amt,id as num,grp as code from work.os10sort; quit;
""" + RESET + VIEW + "%view(work.os10sort)"
    log = run(folder, exe, job, ["C10 BEFORE 640 grp DESCENDING id 4 DOLLAR10.2"] + descriptor("work.os10sort"),
              ("op=sort sink=work", "scan=work columns=3 op=select"))
    if "storage=disk rows=640" not in log or resource_counts(log)["work_peak"] != 17920:
        raise ValueError(log)
    standalone(folder)
    rows = ROWS.replace("work.os10sort", "o.project").replace("grp id amt", "code num amt").replace("grp= id=", "code= num=")
    values = [row.replace("grp=", "code=").replace("id=", "num=") for row in VALUES]
    ordered = [values[0], values[1]] * 160 + [values[2]] * 160 + [values[3]] * 160
    run(folder, exe, VIEW + "%view(o.project)\n" + rows,
        descriptor("o.project", PROJECT, "code DESCENDING num", "") + ordered)
    print("Disk WORK preserved the descriptor through SQL and native reopen, 17920 bytes and zero live handles")


def transport(folder, exe):
    # Keep a WORK member of the same name to catch accidental lookup there.
    job = PROGRAM.split("data work.os10set;")[0] + """
libname x10 xport 'os10sort.xpt';
proc copy in=work out=x10; select os10sort; run;
libname rd xport 'os10sort.xpt';
"""
    cols = dict(COLUMNS, id=ID.replace("w=4", "w=5"))
    check = VIEW + "%view(rd.os10sort)\n" + ROWS.replace("work.os10sort", "rd.os10sort")
    expected = descriptor("rd.os10sort", cols, "", encoding="Default") + VALUES
    log = run(folder, exe, job + check, expected)
    if "SORTEDBY information cannot be copied" not in log:
        raise ValueError(log)
    run(folder, exe, "libname rd xport 'os10sort.xpt';\n" + check, expected)
    job = LIMIT + "proc sort data=o.os10sort out=again; by grp descending id; run;\n" + RESET
    job += VIEW + "%view(again)\n" + ROWS.replace("work.os10sort", "again")
    run(folder, exe, job, descriptor("again", cols) + VALUES, ("scan=xpt columns=3 op=sort",))
    print("V5 member label, short numeric, untagged encoding and sort reset matched on reopen")


def edges(folder, exe):
    run(folder, exe, LIMIT + """
proc sort data=o.os10src out=o.one nodupkey; by grp descending id; run;
proc sort data=o.os10src out=o.two noduprec; by grp descending id; run;
proc sort data=o.os10src out=o.cut(drop=id) nodupkey; by grp descending id; run;
""", plans=("op=sort sink=native",) * 3)
    standalone(folder)
    run(folder, exe, """
%macro flags(m);
proc contents data=o.&m out=k noprint; run;
data _null_; set k; if name='grp' then put "C10 &m " sortedby= nodupkey= noduprec=; run;
%mend;
%flags(one)
%flags(two)
%flags(cut)
""", ["C10 one SORTEDBY=1 NODUPKEY=YES NODUPREC=NO",
      "C10 two SORTEDBY=1 NODUPKEY=NO NODUPREC=YES",
      "C10 cut SORTEDBY=1 NODUPKEY=NO NODUPREC=NO"])

    # Only the last column separates the two rows. The descriptor stops
    # at rank 127, while comparisons must still include rank 130.
    columns = " ".join(f"v{i}=1;" for i in range(1, 130))
    run(folder, exe, f"data o.many; {columns} v130=2; output; v130=1; output; run;")
    standalone(folder)
    job = "proc sort data=o.many out=o.ranked nodupkey; by _all_; run;"
    for limit in ("", "options memsize=1024k;"):
        run(folder, exe, limit + job, plans=("op=sort sink=native",) if limit else (), kib=1024)
        standalone(folder)
        run(folder, exe, """
proc contents data=o.ranked out=keys noprint; run;
data _null_; set keys;
 if varnum=127 or varnum=128 then put 'C10 RANK ' varnum= sortedby= nodupkey=;
run;
data _null_; set o.ranked; put 'C10 LAST ' v130=; run;
""", ["C10 RANK VARNUM=127 SORTEDBY=127 NODUPKEY=YES",
      "C10 RANK VARNUM=128 SORTEDBY=. NODUPKEY=YES", "C10 LAST v130=1", "C10 LAST v130=2"])

    # Change only the encoding byte on an ASCII-only test member.
    path = folder / "many.sas7bdat"
    for tag, name in ((29, "latin1 Western (ISO)"), (62, "wlatin1 Western (Windows)")):
        with path.open("r+b") as handle:
            handle.seek(70)
            handle.write(bytes([tag]))
        run(folder, exe, """%let h=%sysfunc(open(o.many));
%put C10 ENCODING %sysfunc(attrc(&h,ENCODING));
%let rc=%sysfunc(close(&h));""", [f"C10 ENCODING {name}"])
    print("Duplicate flags, 130-key ordering, 127 reported ranks and two legacy encoding tags matched")


def projections(folder, exe, seed):
    """Mix BY order, direction, an optional DROP and one RENAME."""
    rng = random.Random(seed)
    jobs, markers = [], []
    for j in range(36):
        names = rng.sample(list(COLUMNS), 3)
        drop = rng.choice(names + [None])
        renamed = rng.choice([c for c in names if c != drop])
        order = [("DESCENDING " if rng.randrange(2) else "") + c for c in names]
        by = " ".join(order)
        prefix = order[:names.index(drop)] if drop else order
        expected = " ".join(prefix).replace(renamed, f"k{j}")
        opts = (f"drop={drop} " if drop else "") + f"rename=({renamed}=k{j})"
        jobs.append(f"""proc sort data=o.os10src out=work.t{j}({opts}); by {by}; run;
%let h=%sysfunc(open(work.t{j}));
%put C10 T{j} %sysfunc(attrc(&h,SORTEDBY));
%let rc=%sysfunc(close(&h));""")
        markers.append(f"C10 T{j} {expected}".strip())
    for limit in ("", LIMIT):
        run(folder, exe, limit + "\n".join(jobs), markers, ("op=sort sink=work",) * len(jobs) if limit else ())
    print(f"36 mixed-direction sort projections matched in both modes, seed={seed}")


def check(exe, seed=3310):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as root:
        folder = Path(root)
        native(folder, exe)
        disk_work(folder, exe)
        transport(folder, exe)
        edges(folder, exe)
        projections(folder, exe, seed)


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
