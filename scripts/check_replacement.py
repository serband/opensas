"""Tiny permanent members, old readers and interference during publication."""
import errno
import os
from pathlib import Path
import subprocess
import tempfile
import time

from engine_verify import resource_counts


SETUP = """
data o.src;
  length tag $4; label tag='New label'; format id best8.;
  tag='ab'; id=7; output; tag='xy'; id=3; output;
run;
data o.dest; label id='Original'; id=77; run;
"""
COPY = "data o.dest; set o.src; run;"
LIMIT = "options memsize=128k; "
PIPE = "data o.dest; infile 'once' truncover; input x; run;"


def command(exe, root, job):
    (root / "job.sas").write_text("libname o '.';\n" + job)
    return dict(args=[exe, "--work-dir", ".", "job.sas"], cwd=root,
                env=dict(os.environ, OPENSAS_REQUIRE_ENGINE="1", OPENSAS_PLAN="1", OPENSAS_RESOURCES="1"),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def run(exe, root, job, status=0):
    result = subprocess.run(**command(exe, root, job), timeout=10)
    log = result.stderr
    if result.returncode != status or "fallback=" in log or log.count("ERROR") != status:
        raise ValueError(f"{job}: {result.returncode}, {log}")
    counts = resource_counts(log)
    if counts["operator_peak"] > 128 * 1024:
        raise ValueError(counts)
    return log, result.stdout


def compare(exe, root, step, rows):
    # Publish twice from the same starting state. Compare reopened data,
    # labels and status, excluding timestamps and the optional CSV export.
    def result(stream):
        run(exe, root, SETUP)
        member = root / "dest.sas7bdat"
        member.chmod(0o600)
        if stream:
            member = member.rename(root / "DeSt.SAS7BDAT")
            (root / "dest.labels").rename(root / "DeSt.LaBeLs")
        status = "\n%put STATUS &syslast &sysnobs;"
        if step.startswith("proc sql"):
            status += "\n%put SQL &sqlrc &sqlobs;"
        log, _ = run(exe, root, (LIMIT if stream else "") + step + status)
        if (log.count("OPENSAS_PLAN ") != int(stream) or log.count("sink=native ") != int(stream)
                or f"STATUS O.DEST {rows}\n" not in log
                or (step.startswith("proc sql") and f"SQL 0 {rows}\n" not in log)):
            raise ValueError(f"{step}: {log}")
        names = {p.name for p in root.iterdir()}
        if (member.name not in names or (stream and (member.stat().st_mode & 0o777) != 0o600)
                or ("dest.csv" in names) == stream):
            raise ValueError(f"{step}: {names}")
        _, listing = run(exe, root, "proc print data=o.dest noobs; run;")
        labels = root / ("DeSt.LaBeLs" if stream else "dest.labels")
        sidecar = labels.read_bytes() if labels.exists() else None
        for p in (member, labels, root / "dest.csv"):
            p.unlink(missing_ok=True)
        if {p.name for p in root.iterdir()} != {"job.sas", "src.sas7bdat", "src.csv", "src.labels"}:
            raise ValueError(f"leftover files after {step}")
        return listing, sidecar

    expected, actual = result(False), result(True)
    if actual != expected:
        raise ValueError(f"{step}: {expected} vs {actual}")


def contents(root):
    return {p.name: p.read_bytes() for p in root.iterdir() if p.is_file() and p.name != "job.sas"}


def fifo_writer(proc, root):
    deadline = time.monotonic() + 5
    while True:
        try:
            fd = os.open(root / "once", os.O_WRONLY | os.O_NONBLOCK)
            return os.fdopen(fd, "wb", buffering=0)
        except OSError as exc:
            if exc.errno != errno.ENXIO or proc.poll() is not None or time.monotonic() >= deadline:
                raise
            time.sleep(0.01)


def interference(exe, root, changed, fresh=False):
    # A FIFO writer cannot open until the child is reading, after target
    # admission. Keep EOF pending until a competing writer has finished.
    if fresh:
        for suffix in ("sas7bdat", "csv", "labels"):
            (root / f"dest.{suffix}").unlink()
    before = contents(root)
    with subprocess.Popen(**command(exe, root, LIMIT + PIPE)) as proc:
        try:
            with fifo_writer(proc, root) as pipe:
                other = root / changed
                if changed.endswith(".sas7bdat"):
                    # Equal bytes, different inode.
                    incoming = root / "incoming"
                    incoming.write_bytes(before["src.sas7bdat" if fresh else changed])
                    incoming.replace(other)
                else:
                    other.write_bytes(b"id,Competing label,,\n")
                before[changed] = other.read_bytes()
                pipe.write(b"88\n")
            _, log = proc.communicate(timeout=5)
        finally:
            if proc.poll() is None:
                proc.kill()
    resource_counts(log)
    if (proc.returncode != 1 or log.count("ERROR") != 1 or "changed during execution" not in log
            or "fallback=" in log or contents(root) != before):
        raise ValueError(f"competing write to {changed}, fresh={fresh}: {log}")


def locks(exe, root):
    # SAS 9.4 M9 refuses output until the last macro OPEN closes, including
    # a handle obtained through a second libref to the same directory.
    run(exe, root, SETUP.replace("id=77;", "id=77; output; id=42; output;"))
    before = contents(root)
    start = """
libname z './';
options nosyntaxcheck;
%let a=%sysfunc(open(o.dest,i));
%let b=%sysfunc(open(z.dest,i));
%let rc=%sysfunc(fetch(&a));
%put FIRST %sysfunc(getvarn(&a,1));
"""
    for step in (COPY, PIPE, "proc sort data=o.src out=o.dest; by id; run;",
                 "proc sort data=o.dest; by id; run;",
                 "proc means data=o.src nway noprint; class tag; var id; output out=o.dest sum=tot; run;",
                 "proc summary data=o.src nway; class tag; var id; output out=o.dest sum=tot; run;",
                 "proc sql; create table o.dest as select id+1 as n from o.src; quit;",
                 "proc sql; create table o.dest as select tag,count(*) as n from o.src group by tag; quit;"):
        sql = step.startswith("proc sql")
        status = "1012" if sql or step.startswith("data") else "3000"
        report = "%put STATUS &syserr" + (" &sqlrc &sqlobs;" if sql else ";")
        expected = "STATUS " + status + (" 24 0" if sql else "")
        for options in ("", LIMIT):
            log, _ = run(exe, root, start + options + step + report + """
%let rc=%sysfunc(fetch(&a));
%let rc=%sysfunc(fetch(&b));
%put HELD %sysfunc(getvarn(&a,1)) %sysfunc(getvarn(&b,1)) %sysfunc(varlabel(&b,1));
%put CLOSE %sysfunc(close(&a)) %sysfunc(close(&b));
""", 1)
            if ("FIRST 77" not in log or "in use" not in log or expected + "\n" not in log
                    or "HELD 42 77 Original\nCLOSE 0 0" not in log or before != contents(root)):
                raise ValueError((step, log))
    log, _ = run(exe, root, start + LIMIT + """
%let rc=%sysfunc(close(&a));
""" + PIPE + """
%put ONE &syserr;
%let rc=%sysfunc(close(&b));
""" + COPY + """
%put NONE &syserr &syslast &sysnobs;
%let c=%sysfunc(open(z.dest));
%put NEW %sysfunc(varname(&c,1)) %sysfunc(varlen(&c,1)) %sysfunc(varlabel(&c,1));
%put CLOSED %sysfunc(close(&c));
""", 1)
    if ("ONE 1012" not in log or "NONE 0 O.DEST 2" not in log or "NEW tag 4 New label" not in log
            or log.count("sink=native ") != 1):
        raise ValueError(log)


def in_place(exe, root):
    peaks = []
    for count in (16, 4096):
        (root / "source").write_text("".join(f"{i} abc\n" for i in range(1, count + 1)))
        run(exe, root, LIMIT + "data o.dest; length txt $48; infile 'source' truncover; input id txt $; run;")
        member = root / "dest.sas7bdat"
        old_size = member.stat().st_size
        log, _ = run(exe, root, LIMIT + "data o.dest; set o.dest; id=id+10; run; %put UPDATED &sysnobs;")
        peaks.append(resource_counts(log)["operator_peak"])
        if "sink=native " not in log or f"UPDATED {count}\n" not in log:
            raise ValueError(log)
        if count == 4096 and min(old_size, member.stat().st_size) <= 128 * 1024:
            raise ValueError("in-place test must exceed the operator budget")
        verify = f"data _null_; set o.dest; if _n_=1 or _n_={count} then put id= txt=; run;"
        log, _ = run(exe, root, LIMIT + verify)
        if f"id=11 txt=abc\nid={count+10} txt=abc\n" not in log:
            raise ValueError(log)
        member.unlink()
    if not peaks[0] or peaks[0] != peaks[1]:
        raise ValueError(f"operator memory changed with row count: {peaks}")
    print(f"Permanent replacement matched, in-place peaks at 16 and 4096 rows: {peaks} bytes")


def check(exe):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        root = Path(tmp)
        in_place(exe, root)
        (root / "source").unlink()
        for step in (COPY, "proc sort data=o.src out=o.dest; by id; run;",
                     "proc means data=o.src nway noprint; class tag; var id; output out=o.dest sum=tot; run;",
                     "proc summary data=o.src nway; class tag; var id; output out=o.dest sum=tot; run;",
                     "proc sql; create table o.dest as select id+1 as n from o.src; quit;",
                     "proc sql; create table o.dest as select tag,count(*) as n from o.src group by tag; quit;"):
            compare(exe, root, step, 2)
        compare(exe, root, "data o.dest; set o.src; where id<0; run;", 0)
        run(exe, root, SETUP)
        log, listing = run(exe, root, """
libname z './';
proc print data=z.dest; run;
%let a=%sysfunc(open(o.dest));
%let b=%sysfunc(open(z.dest));
%put READERS %sysfunc(attrn(&a,nobs)) %sysfunc(varlabel(&b,1));
%put CLOSED %sysfunc(close(&a)) %sysfunc(close(&b));
""" + LIMIT + COPY + """
%let c=%sysfunc(open(z.dest));
%put FRESH %sysfunc(attrn(&c,nobs)) %sysfunc(varlabel(&c,1)) %sysfunc(close(&c));
options memsize=max; proc print noobs; run; proc print data=z.dest noobs; run;
""")
        if ("READERS 1 Original\nCLOSED 0 0" not in log or "FRESH 2 New label 0" not in log
                or listing.count("ab") != 2 or listing.count("77") != 1 or "sink=native" not in log):
            raise ValueError((log, listing))
        log, _ = run(exe, root, "data o.dest; x=13; run;" + LIMIT + COPY, 1)
        if "output_library" not in log or "13" not in (root / "dest.csv").read_text():
            raise ValueError(f"pending output lost: {log}")
        os.mkfifo(root / "once")
        locks(exe, root)
        for name, fresh in (("dest.labels", False), ("dest.sas7bdat", False), ("dest.sas7bdat", True)):
            run(exe, root, SETUP)
            interference(exe, root, name, fresh)
        run(exe, root, SETUP)
        run(exe, root, "data o.safe(encrypt=aes2 encryptkey='DemoKey42'); id=77; run;")
        for job, reason in ((PIPE.replace("dest", "safe"), "KeyRequired"),
                            ("options memsize=8k; " + PIPE, "MEMSIZE=8192"),
                            ("proc sql; create table o.dest as select id from o.dest; quit;", "not_fresh")):
            before = contents(root)
            log, _ = run(exe, root, LIMIT + job, 1)
            if reason not in log or contents(root) != before:
                raise ValueError((job, log))

        # The tiny native writer emits a single 64-bit MIX page. Advertise
        # metadata blocks only, leaving the declared observation missing.
        member = root / "dest.sas7bdat"
        saved = member.read_bytes()
        page = int.from_bytes(saved[200:204], "little")
        if saved[page+32:page+34] != b"\x00\x02":
            raise ValueError("expected one MIX page")
        member.write_bytes(saved[:page+34] + saved[page+36:page+38] + saved[page+36:])
        before = contents(root)
        log, _ = run(exe, root, LIMIT + COPY, 1)
        if "damaged or truncated" not in log or contents(root) != before:
            raise ValueError(log)
        member.write_bytes(saved)
        for file, reason in (("dest.SAS7BNDX", "IndexedMember"), ("dest.labels", "AccessDenied"),
                             ("dest.sas7bdat", "AccessDenied"), ("dest.sas7bdat", "damaged or truncated")):
            target = root / file
            if reason == "AccessDenied":
                target.chmod(0o400)
            else:
                target.write_bytes(b"keep")
            before = contents(root)
            # No writer exists. A premature FIFO open times out.
            log, _ = run(exe, root, LIMIT + PIPE, 1)
            if reason not in log or before != contents(root):
                raise ValueError((file, log))
            if file.endswith("BNDX"):
                target.unlink()
            else:
                target.chmod(0o600)


if __name__ == "__main__":
    Path(".zig-cache").mkdir(exist_ok=True)
    check(Path("zig-out/bin/opensas").resolve(strict=True))
