"""Cross-check bounded external INPUT against the interpreter and known rows."""
import csv
import io
import os
from pathlib import Path
import random
import re
import subprocess
import tempfile

from engine_verify import execute


def run(exe, folder, program, budget="256k", status=0):
    env = dict(os.environ, OPENSAS_PLAN="1", OPENSAS_REQUIRE_ENGINE="1")
    job = folder / "read.sas"
    job.write_text(f"options memsize={budget};\n" + program)
    proc = subprocess.run([exe, "--work-dir", ".", job.name], cwd=folder, env=env,
                          timeout=60, capture_output=True, text=True)
    if proc.returncode != status or "fallback=" in proc.stderr:
        raise ValueError(f"Unexpected INFILE status {proc.returncode}\n{proc.stderr[:1200]}")
    return proc.stderr


def paired(exe, folder, text, program):
    (folder / "in.csv").write_bytes(text.encode())
    ordinary = run(exe, folder, program, "max")
    shared = run(exe, folder, program)
    trace = [line for line in shared.splitlines() if line.startswith("OPENSAS_PLAN ")]
    actual = [line for line in shared.splitlines() if not line.startswith(("OPENSAS_PLAN ", "OPENSAS_WORK "))]
    if (len(trace) != 1 or "scan=infile " not in trace[0] or "op=data " not in trace[0]
            or actual != ordinary.splitlines()):
        raise ValueError(f"INFILE mismatch\n{program}\n{ordinary[:500]}\n{shared[:700]}")
    return shared


def csv_rows(exe, folder, text, storage):
    log = paired(exe, folder, text, """filename raw 'in.csv';
data have;
  length name $16 note $16;
  infile raw dsd truncover firstobs=2 end=eof;
  input id name $ note $;
  last=eof;
run;
options memsize=max;
data _null_;
  set have;
  put 'ROW|' id 8. '|' name $16. '|' note $16. '|' last 1.;
run;
""")
    rows = list(csv.reader(io.StringIO(text, newline="")))[1:]
    expected = []
    for i, row in enumerate(rows):
        ident, name, note = (row + ["", "", ""])[:3]
        expected.append((ident or ".", name, note, str(int(i + 1 == len(rows)))))
    actual = [tuple(c.strip() for c in line[4:].split("|"))
              for line in log.splitlines() if line.startswith("ROW|")]
    if actual != expected or f"storage={storage} rows={len(rows)} " not in log:
        raise ValueError(f"CSV mismatch {actual[:5]} vs {expected[:5]}\n{log[-600:]}")


def record_cases(exe, folder):
    # Preserve characters across refills, count physical lines in diagnostics,
    # and discard the partial observation when FLOWOVER reaches EOF.
    cases = [
        ("", "a $ b $", "AAAAAAA1\n\nBBBBBBB2\nCCCCCCC3\nDDDDDDD4\nEND", "a= b="),
        ("dsd", "a :$12. b c", "foo,2\n3\nbar,bad,9\nzed,4,5", "a= b= c="),
        ("missover", "a b", "1\n2 3\n4", "a= b="),
        ("truncover", "a $4. b 2.", "ab\nhiXX12\n", "a= b="),
        ("", "a $4. b 2.", "ab\nhiXX12\n", "a= b="),
        ("truncover", "a b", "", "a= b="),
        ("truncover length=n linesize=10", "a $", "abcdefghijklm\n\n3", "a= n= _infile_"),
        ("firstobs=2 obs=3 lrecl=4", "a $", "skipped\n1\n23\nlonger4", "a="),
        ("truncover length=n", "a $", "a" * 16383 + "\r\n" + "Z" * 300000 + "\nabc", "a= n="),
    ]
    for opts, fields, text, output in cases:
        paired(exe, folder, text, f"""data _null_;
  infile 'in.csv' {opts} end=done;
  input {fields};
  put {output} done=;
run;
""")
    log = paired(exe, folder, "foo,2\nbar,5\nzed,6", """data _null_;
  infile 'in.csv' dsd;
  input a $ b;
  prior=lag(a);
  put a= prior=;
run;
""")
    if "a=bar prior=foo" not in log or "a=zed prior=bar" not in log:
        raise ValueError(f"Character queue changed across refills\n{log}")


def pad_cases(exe, folder):
    # SAS OnDemand 9.4 M9, tests/fixtures/stream_pad.sas. These values
    # independently check the shared reader, including an entirely blank field.
    for mode, fields, fmt, values, lengths in [
        ("pad truncover", "x $ 1-2 y $ 3-6", "$4.", ["12", "", "", "0123"], [6]*4),
        ("nopad truncover", "x $ 1-2 y $ 3-6", "$4.", ["12", "", "", "0123"], [4, 1, 0, 6]),
        ("pad", "x $2. y bz4.", "4.", ["1200", "0", "0", "123"], [6]*4),
    ]:
        for text in ("AB12\nQ\n\nXY0123\n", "AB12\r\nQ\r\n\r\nXY0123extra"):
            log = paired(exe, folder, text, f"""data _null_;
  infile 'in.csv' {mode} lrecl=6 length=n end=done;
  input {fields};
  put 'PAD|' x $2. '|' y {fmt} '|' n 2. '|' done 1.;
run;
""")
            rows = [[c.strip() for c in line[4:].split("|")]
                    for line in log.splitlines() if line.startswith("PAD|")]
            expected = [[x, y, str(n), str(int(i == 3))] for i, (x, y, n) in
                        enumerate(zip(["AB", "Q", "", "XY"], values, lengths))]
            if rows != expected:
                raise ValueError(f"{mode} {rows} vs {expected}\n{log[:600]}")


def generated(exe, folder, seed):
    rng = random.Random(seed)
    for delim, option in [(" ", ""), (",", "dsd"), ("|", "dlm='|'")]:
        for mode in ("flowover", "missover", "truncover"):
            for fields in ("a $ b $ c $", "a :$12. b c", "a $3. b $4. c $2.", "a $ 1-3 b $ 4-6 c $"):
                values = ["", "aa", "1", "3", "2", "-4", 'x"y', '"x""y"', '"x,y"', "abcde"]
                rows = [delim.join(rng.choice(values) for _ in range(rng.randrange(5)))
                        for _ in range(25)]
                text = rng.choice(("\n", "\r\n")).join(rows)
                paired(exe, folder, text, f"""data _null_;
  infile 'in.csv' {option} {mode} firstobs={rng.randint(1, 6)} obs={rng.randint(7, 23)}
         lrecl={rng.randint(2, 20)} end=done length=n;
  input {fields};
  put a= b= c= done= n= _infile_;
run;
""")
    print(f"36 generated INFILE cases matched the interpreter, seed={seed}")


def failures(exe, folder):
    for statement, budget, message in [
        ("infile 'absent.csv'; input id @@;", "256k", "Physical file does not exist"),
        ("infile 'absent.csv'; input id; input z;", "256k", "Bounded execution required"),
        ("infile 'absent.csv' pad; input x $2.;", "256k", "Physical file does not exist"),
        ("infile 'in.csv' pad lrecl=500000; input x $2.;", "32k", "MEMSIZE=32768 is too small"),
        ("infile 'absent.csv'; input id;", "256k", "Physical file does not exist"),
        ("infile 'in.csv'; input id;", "32k", "MEMSIZE=32768 is too small"),
    ]:
        log = run(exe, folder, f"data _null_; {statement} run;", budget, 1)
        if message not in log:
            raise ValueError(f"Expected {message} in {log[:600]}")
    # Fail after the WORK writer has already spilled. A one-shot read must
    # not replay PUT or replace the old table with a partial result.
    (folder / "in.csv").write_text("1,5\n" * 2400 + "1\n")
    log = run(exe, folder, """options nosyntaxcheck;
data dest; x=17; run;
options memsize=256k;
data dest;
  infile 'in.csv' dsd stopover;
  input x y;
  if _n_=1 then put 'MARKER';
run;
options memsize=max;
data _null_; set dest; put x=; run;
""", "max", 1)
    if (log.splitlines().count("MARKER") != 1 or log.count("(STOPOVER)") != 1
            or [line for line in log.splitlines() if line.startswith("x=")] != ["x=17"]):
        raise ValueError(f"Failed INFILE load replayed or replaced WORK\n{log[:600]}")


def scale(exe, folder, pad):
    peaks, rss = [], []
    for n in (4096, 65536):
        if pad:
            record = b"AB12\r\n"
            delta = 1200 + 512
            program = """options memsize=256k;
data _null_;
  infile 'in.csv' pad lrecl=512 length=n end=eof;
  input x $2. y bz4.;
  retain checksum 0;
  checksum = checksum + y + n;
  if eof then put _infile_;
  if eof then put 'CHECKSUM=' checksum ' ROWS=' _n_;
run;
"""
        else:
            # Escaped quotes need scratch space on every row.
            record = b'7,"alpha,""beta""",11,13,17\n'
            delta = 7 * 7 + 11 * 13 + 13 * 17 + 17 * 19
            program = """options memsize=256k;
data _null_;
  infile 'in.csv' dsd end=eof;
  input id grp :$20. qty v w;
  retain checksum 0;
  checksum = checksum + id * 7 + qty * 13 + v * 17 + w * 19;
  if eof then put 'CHECKSUM=' checksum ' ROWS=' _n_;
run;
"""
        (folder / "in.csv").write_bytes(record * n)
        log, _, memory = execute(folder, exe, program)
        check = re.findall(r"CHECKSUM=\s*(\d+)\s+ROWS=\s*(\d+)", log)
        trace = re.findall(r"scan=infile .* rows=(\d+) .* peak=(\d+)", log)
        checksum = n * delta
        if (check != [(str(checksum), str(n))] or len(trace) != 1
                or int(trace[0][0]) != n or not 0 < int(trace[0][1]) <= 256 * 1024):
            raise ValueError(f"Checksum or trace mismatch for {n} records\n{log[:1000]}")
        if pad and not any(line.startswith("AB12") for line in log.splitlines()):
            raise ValueError("The padded _INFILE_ record was lost")
        peaks.append(int(trace[0][1]))
        rss.append(memory)
    if peaks[1] > peaks[0] + 4096:
        raise ValueError(f"INFILE memory grew with record count {peaks}")
    if rss[1] > rss[0] + 8192:
        raise ValueError(f"INFILE process memory grew by over 8 MiB {rss}")
    print(f"INFILE pad={pad} 4096 and 65536 records matched, engine peaks {peaks} bytes, RSS {rss} KiB")


def check(exe, seed=94):
    with tempfile.TemporaryDirectory(dir=".zig-cache") as tmp:
        folder = Path(tmp)
        csv_rows(exe, folder, 'id,name,note\r\n1,"A, B",ok\r\n2,,short\r\n'
                 '3,"S""T","a,b"\r\n,,tail\r\n5,only', "memory")
        csv_rows(exe, folder, "\r\n".join(["id,name,note"] +
                 [f'{i},"row, {i}",v{i}' for i in range(1, 1026)]), "disk")
        # No explicit length. The first step must bind the eight-byte
        # list default before opening the file, then feed a streaming SET.
        (folder / "in.csv").write_text("abcdefghijk 1\nnext 2")
        handoff = run(exe, folder, """data have;
  infile 'in.csv';
  input name $ id;
run;
data _null_; set have; put name= id=; run;
""")
        if ("scan=infile" not in handoff or handoff.count("op=data") != 2
                or "name=abcdefgh id=1\nname=next id=2" not in handoff):
            raise ValueError(f"Streamed WORK handoff failed\n{handoff[:600]}")
        record_cases(exe, folder)
        pad_cases(exe, folder)
        generated(exe, folder, seed)
        failures(exe, folder)
        scale(exe, folder, False)
        scale(exe, folder, True)
