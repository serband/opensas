"""Check ordered SET on native files or disk-backed WORK. Report CLI peak RSS."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from bench_engine import generate, payload


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, default=Path("zig-out/bin/opensas"))
    parser.add_argument("--rows", type=int, default=100_000)
    parser.add_argument("--mib", type=int, default=2)
    parser.add_argument("--work", action="store_true")
    args = parser.parse_args()
    if args.rows < 5 or args.mib < 1:
        parser.error("use at least five rows and a positive MiB limit")
    exe = args.exe.resolve(strict=True)
    Path(".zig-cache").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=".zig-cache") as temp:
        folder = Path(temp)
        generate(folder, exe, args.rows)
        program = f"libname o '.'; options memsize={args.mib}m; "
        if args.work:
            program += "data stage; set o.src; run; "
        source = "stage" if args.work else "o.src"
        program += f"""
data _null_;
  length previous $64;
  set {source} end=done nobs=total;
  by id;
  where mod(id,2)=1;
  previous=lag(payload);
  delta=dif(id);
  if first.id and last.id then seen+1;
  if done then put 'ORDERED ' total= seen= id= previous= delta=;
run;
"""
        (folder / "ordered.sas").write_text(program)
        with (folder / "ordered.log").open("w+") as log:
            with subprocess.Popen([exe, "--work-dir", ".", "ordered.sas"], cwd=folder,
                                  env=dict(os.environ, OPENSAS_PLAN="1"), stderr=log) as proc:
                _, status, usage = os.wait4(proc.pid, 0)
                proc.returncode = os.waitstatus_to_exitcode(status)
            log.seek(0)
            messages = log.read()
        plans = [dict(pair.split("=", 1) for pair in line.split()[1:])
                 for line in messages.splitlines() if line.startswith("OPENSAS_PLAN ") and "op=data " in line]
        n = (args.rows + 1) // 2
        last = 2*n - 1
        expected = (f"ORDERED total={args.rows} seen={n} id={last} "
                    f"previous={payload(last-2).decode().strip()} delta=2")
        if (proc.returncode or expected not in " ".join(messages.split()) or
                len(plans) != 1 + int(args.work) or plans[-1].get("sink") != "discard" or
                plans[-1]["scan"] != ("work" if args.work else "native") or
                int(plans[-1]["rows"]) != args.rows or int(plans[-1]["selected"]) != n or
                any(int(plan["peak"]) > args.mib * 1024**2 for plan in plans)):
            raise RuntimeError(messages)
        print(json.dumps(dict(rss_kib=usage.ru_maxrss // (1024 if sys.platform == "darwin" else 1),
                              plans=plans)))


if __name__ == "__main__":
    main()
