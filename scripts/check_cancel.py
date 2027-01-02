"""Compare RUN CANCEL with SAS 9.4 and interrupt a single owned CLI child."""
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import tempfile
import time

from check_replacement import COPY, LIMIT, PIPE, SETUP, command, contents, fifo_writer, run
from engine_verify import resource_counts


def statements(exe, root):
    fixture = Path(__file__).resolve().parents[1] / "tests/fixtures/stream_cancel.sas"
    start, rest = fixture.read_text().split("/* Interactive interrupt */")
    job = start + rest.split("/* Second submission */")[1]
    for name in ("os07sum", "os07sort"):
        job += f"""
%let h=%sysfunc(open(work.{name}));
%put C07 {name} %sysfunc(attrn(&h,nobs)) %sysfunc(attrn(&h,nvars)) %sysfunc(close(&h));
"""
    expected = """C07 DATA 1 WORK.OS07SRC 2
C07 SORT 1 WORK.OS07SRC -1
C07 CHECK id=77
C07 CHECK id=42
C07 OLD id=77
C07 OLD id=42
C07 FRESH 1 1 0
C07 SUMMARY 1 1 -1 1
C07 SQL 0 2
C07 AGAIN id=3
C07 AGAIN id=7
C07 SORTF 1 1 -1 1
C07 MEANS 1 1 -1
C07 SQLF 0 0 2 1
C07 KEEP id=77
C07 KEEP id=42
C07 os07sum 0 0 0
C07 os07sort 0 0 0""".splitlines()
    for options in ("", LIMIT):
        kwargs = command(exe, root, options + job)
        # The two setup steps use literal OUTPUT and run in memory.
        kwargs["env"].pop("OPENSAS_REQUIRE_ENGINE")
        result = subprocess.run(**kwargs, timeout=10)
        log = result.stderr
        resource_counts(log)
        rows = [line for line in log.splitlines()
                if line.startswith("C07 ") and not line.startswith(("C07 VERSION ", "C07 LIVE "))]
        if (result.returncode or rows != expected or log.count("not executed at") != 6
                or (options and log.count("op=select ") != 2)):
            raise ValueError(log)


def interrupt(exe, root, rows):
    run(exe, root, SETUP + f"""
data o.source;
  length tag $48;
  do id={rows} to 1 by -1; tag='x'; output; end;
run;
""")
    before = contents(root)
    # Keep the preceding sort's WORK output live across the interrupted step.
    job = (LIMIT + "options nosyntaxcheck; proc sort data=o.source out=sorted; by id; run; "
           + PIPE + " %put SHOULD_NOT_RUN; " + COPY)
    with subprocess.Popen(**command(exe, root, job)) as proc:
        try:
            # On macOS a writer can connect before the child's open() returns.
            # Wait until it consumes a row. An interrupt during open could
            # restart the open after the sole writer has already gone away.
            with fifo_writer(proc, root) as pipe:
                observer = os.open(root / "once", os.O_RDONLY | os.O_NONBLOCK)
                try:
                    pipe.write(b"99\n")
                    deadline = time.monotonic() + 5
                    while select.select([observer], [], [], 0)[0]:
                        if proc.poll() is not None or time.monotonic() >= deadline:
                            raise ValueError("CLI did not consume the first row")
                        time.sleep(0.005)
                    proc.send_signal(signal.SIGINT)
                finally:
                    os.close(observer)
                # Closing the writer releases a read already blocked in the OS.
            _, log = proc.communicate(timeout=5)
        finally:
            if proc.poll() is None:
                proc.kill()
    counts = resource_counts(log)
    if (counts["operator_peak"] > 128 * 1024 or (rows == 4096 and counts["work_peak"] < rows * 56)
            or "op=sort" not in log):
        raise ValueError(log)
    if (proc.returncode != 1 or log.count("ERROR") != 1 or "Execution cancelled by user." not in log
            or "SHOULD_NOT_RUN" in log or "fallback=" in log or contents(root) != before):
        raise ValueError(log)
    run(exe, root, LIMIT + COPY)
    print(f"SIGINT rows={rows} input_bytes={len(before['source.sas7bdat'])} {counts}")


def check(exe):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        statements(exe, root)
        if sys.platform == "darwin" or sys.platform.startswith("linux"):
            os.mkfifo(root / "once")
            for rows in (16, 4096):
                interrupt(exe, root, rows)


if __name__ == "__main__":
    check(Path("zig-out/bin/opensas").resolve())
    print("RUN CANCEL and CLI interrupt checks passed")
