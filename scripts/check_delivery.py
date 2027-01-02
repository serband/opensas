"""Compare CLI output byte for byte while sampling child RSS on macOS/Linux."""
import argparse
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

from engine_verify import resource_counts


def environment(strict=True, trace=False):
    return dict(os.environ, OPENSAS_REQUIRE_ENGINE=str(int(strict)),
                OPENSAS_PLAN=str(int(trace)), OPENSAS_RESOURCES=str(int(trace)))


def source(root, rows):
    with (root / "source").open("wb") as stream:
        for i in range(0, rows, 8192):
            stream.write(b"1\n" * min(rows - i, 8192))


def program(kind, rows):
    if kind == "loop":
        return f"data _null_; do i=1 to {rows}; put i z7.; end; run;"
    scan = "infile 'source' truncover; input x;"
    if kind == "sql":
        return (f"options memsize=128k; data src; {scan} id=_n_; keep id; run;"
                "proc sql; select id from src; quit;")
    dest = "file print;" if kind == "print" else ""
    return f"options memsize=128k; data _null_; {scan} i=_n_; {dest} put i z7.; run;"


def expected(kind, rows):
    width = max(2, len(str(rows)))
    if kind == "sql" and rows:
        yield f"{'id':>{width}}\n{'-' * width}\n".encode()
    fmt = f"%{width}d\n" if kind == "sql" else "%07d\n"
    for start in range(1, rows + 1, 4096):
        yield "".join(fmt % i for i in range(start, min(start + 4096, rows + 1))).encode()


def timeout(*_):
    raise TimeoutError("CLI output check exceeded 180 seconds")


def measure(exe, root, kind, rows, reference=False):
    (root / "job.sas").write_text(program(kind, rows))
    listing = kind in ("print", "sql")
    strict = kind != "loop" and not (reference and kind == "print")
    with tempfile.TemporaryFile(dir=root) as other:
        with subprocess.Popen([exe, "--work-dir", ".", "job.sas"], cwd=root,
                              stdout=subprocess.PIPE if listing else other,
                              stderr=other if listing else subprocess.PIPE,
                              env=environment(strict, listing)) as proc:
            pipe = proc.stdout if listing else proc.stderr
            previous = signal.signal(signal.SIGALRM, timeout)
            signal.alarm(180)
            try:
                size = 0
                for block in expected(kind, rows):
                    actual = pipe.read(len(block))
                    if actual != block:
                        pos = next((i for i, pair in enumerate(zip(actual, block))
                                    if pair[0] != pair[1]), len(actual))
                        other.seek(0)
                        raise ValueError(f"{kind} {rows} mismatch at {size+pos}: "
                                         f"{actual[pos:pos+50]!r} vs {block[pos:pos+50]!r}, {other.read(500)!r}")
                    size += len(block)
                if pipe.read(1):
                    raise ValueError(f"{kind} {rows} unexpected bytes after {size}")
                _, status, usage = os.wait4(proc.pid, 0)
                proc.returncode = os.waitstatus_to_exitcode(status)
            except BaseException:
                proc.kill()
                raise
            finally:
                signal.alarm(0)
                signal.signal(signal.SIGALRM, previous)
        other.seek(0)
        log = other.read().decode()
    if proc.returncode or (not listing and log):
        raise ValueError(f"{kind} exit {proc.returncode}: {log[:500]}")
    if listing:
        counts = resource_counts(log)
        if strict and ("scan=infile" not in log or "fallback=" in log
                       or (kind == "sql" and "sink=listing" not in log)):
            raise ValueError(f"missing streaming plan: {log[:500]}")
        if kind == "print" and counts["temp_written"]:
            raise ValueError(f"separate FILE PRINT unexpectedly spilled: {counts}")
    rss = usage.ru_maxrss // (1024 if sys.platform == "darwin" else 1)
    return rss, size


def ordering(exe, root):
    # Exercise both channels beyond a window, hold a line across statements,
    # rewind its column and flush the pending log before the macro message.
    rows = 3000
    job = f"""title 'P';
data _null_; do i=1 to {rows};
  file print; put i z7. @; put @2 'm'; putlog 'entry-' i;
end; run;
%put MAC;
data _null_; put 'tail'; run;
"""
    listing = b"P\n" + "".join(f"0m{i:05d}\n" for i in range(1, rows + 1)).encode()
    log = "".join(f"entry-{i}\n" for i in range(1, rows + 1)).encode() + b"MAC\n"
    (root / "job.sas").write_text(job)
    for merged in (False, True):
        result = subprocess.run([exe, "--work-dir", ".", "job.sas"], cwd=root, env=environment(False),
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT if merged else subprocess.PIPE,
                                timeout=15)
        want = (log + listing + b"tail\n", None) if merged else (listing, log + b"tail\n")
        if result.returncode or (result.stdout, result.stderr) != want:
            raise ValueError(f"CLI output order changed (merged={merged}): "
                             f"{result.stdout[:80]!r} {(result.stderr or b'')[:100]!r}")


def staged_output(exe, root):
    # Large SQL reports have to stage privately. The first SELECT ends
    # with a footnote and the second starts with a fresh title.
    rows = 5000
    source(root, rows)
    sql = "title 'A'; footnote 'B';" + program("sql", rows).replace("quit;", "select id from src; quit;")
    (root / "job.sas").write_text(sql)
    result = subprocess.run([exe, "--work-dir", ".", "job.sas"], cwd=root, env=environment(trace=True),
                            capture_output=True, timeout=15)
    report = b"A\n" + b"".join(expected("sql", rows)) + b"B\n"
    stats = resource_counts(result.stderr.decode())
    if result.returncode or result.stdout != report * 2 or stats["temp_written"] < 2 * 16384:
        raise ValueError(f"staged listing changed: {result.stderr[:400]!r}")
    # A merged stream must preserve listing/log order. Deny it a spill
    # directory and ensure no private prefix reaches the destination.
    (root / "job.sas").write_text(program("print", rows))
    result = subprocess.run([exe, "--work-dir", "absent", "job.sas"], cwd=root,
                            env=environment(), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=15)
    if result.returncode != 1 or result.stdout != b"ERROR: Cannot write listing (SpillIoError)\n":
        raise ValueError(f"failed staged output: {result.returncode} {result.stdout[:300]!r}")


def broken_pipe(exe, root, kind, rows):
    listing = kind != "put"
    job = program(kind, rows)
    if kind != "sql":
        job = "libname o '.'; " + job.replace("_null_", "o.dest")
    (root / "job.sas").write_text(job)
    rd, wr = os.pipe()
    os.close(rd)
    try:
        result = subprocess.run([exe, "--work-dir", ".", "job.sas"], cwd=root, env=environment(trace=listing),
                                stdout=wr if listing else subprocess.PIPE,
                                stderr=subprocess.PIPE if listing else wr, timeout=15)
    finally:
        os.close(wr)
    log = result.stderr or b""
    if result.returncode != 1 or result.stdout or list(root.glob("dest*")):
        raise ValueError(f"{kind} failed pipe: exit {result.returncode}, {log[:500]!r}")
    if listing:
        resource_counts(log.decode())
        if log.count(b"ERROR:") != 1 or b"Cannot write listing (BrokenPipe)" not in log or b"fallback" in log:
            raise ValueError(f"{kind} unexpected failure: {log[:500]!r}")


def traced_log(exe, root):
    # Nine bytes per row leaves a record straddling the 16 KiB boundary.
    # The plan trace must appear on its own line, never inside that row.
    source(root, 3000)
    (root / "job.sas").write_text(program("put", 3000).replace("put i", "put 'r' i"))
    result = subprocess.run([exe, "--work-dir", ".", "job.sas"], cwd=root, env=environment(trace=True),
                            capture_output=True, timeout=15)
    resource_counts(result.stderr.decode())
    lines = result.stderr.splitlines(keepends=True)
    records = [line for line in lines if not line.startswith((b"OPENSAS_PLAN ", b"OPENSAS_RESOURCES "))]
    if (result.returncode or result.stdout or not any(line.startswith(b"OPENSAS_PLAN scan=infile ") for line in lines)
            or records != [f"r{i:07d}\n".encode() for i in range(1, 3001)]):
        raise ValueError("plan trace interrupted a PUT record")


def interrupted_listing(exe, root):
    # Accept an exact prefix, then close the reader while more than the OS
    # pipe capacity remains. The DATA step must abandon its private table.
    source(root, 262144)
    job = "libname o '.'; " + program("print", 262144).replace("_null_", "o.dest")
    (root / "job.sas").write_text(job)
    with subprocess.Popen([exe, "--work-dir", ".", "job.sas"], cwd=root, env=environment(trace=True),
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        previous = signal.signal(signal.SIGALRM, timeout)
        signal.alarm(180)
        try:
            prefix = proc.stdout.read(16384)
            proc.stdout.close()
            log = proc.stderr.read()
            proc.wait()
        except BaseException:
            proc.kill()
            raise
        finally:
            signal.alarm(0)
            signal.signal(signal.SIGALRM, previous)
    resource_counts(log.decode())
    if (prefix != b"".join(expected("print", 2048)) or proc.returncode != 1
            or log.count(b"BrokenPipe") != 1 or list(root.glob("dest*"))):
        raise ValueError(f"unexpected interrupted listing: {proc.returncode}, {log[:400]!r}")


def check(exe, rows=65536, reference=None):
    cache = Path(".zig-cache")
    cache.mkdir(exist_ok=True)
    exe = Path(exe).resolve()
    with tempfile.TemporaryDirectory(dir=cache) as folder:
        root = Path(folder)
        ordering(exe, root)
        staged_output(exe, root)
        traced_log(exe, root)
        interrupted_listing(exe, root)
        if reference:
            ordering(reference, root)
        baseline = {}
        for count in (0, 1, 2047, 2048, 2049, 8192, rows):
            source(root, count)
            for kind in ("print", "put", "sql", "loop"):
                if kind == "loop" and count < 8192:
                    continue
                rss, size = measure(exe, root, kind, count)
                if count == 8192:
                    baseline[kind] = rss
                if count == rows:
                    detail = ""
                    if reference:
                        old, _ = measure(reference, root, kind, count, reference=True)
                        detail = f", reference {old} KiB"
                    print(f"{kind}: {rows} rows, {size} exact bytes, RSS {baseline[kind]} -> {rss} KiB{detail}",
                          flush=True)
                    if rss > baseline[kind] + 8192:
                        raise ValueError(f"{kind} grew by more than 8 MiB")
                if count in (1, 8192) and kind != "loop":
                    broken_pipe(exe, root, kind, count)
        if set(os.listdir(root)) != {"job.sas", "source"}:
            raise ValueError(f"leftover output: {os.listdir(root)}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, default=Path("zig-out/bin/opensas"))
    parser.add_argument("--reference", type=Path)
    args = parser.parse_args()
    check(args.exe, 1_000_000, args.reference.resolve() if args.reference else None)
