#!/usr/bin/env python3
"""Run programs under Valgrind's Memcheck, in parallel, children included.

    python3 tools/memcheck.py [-j N] [--timeout S] [--keep DIR] [FILE...]

With no FILE, runs every tests/test_*.py and tests/cpython/test_*.py from its
CPython-compiled .pyc.  Needs ./apython-no-int-freelist (`make check-memcheck`
builds it), and turns the pool allocator off, so that a freed block returns to
libc and using it again is an error Memcheck can see.

It reports memory errors, not test results: some tests assert a timing, or a
system call, that does not survive Valgrind.  Exit status is 1 when any
program has an error or times out.
"""
import argparse
import concurrent.futures as cf
import os
import py_compile
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
EXE = ROOT / "apython-no-int-freelist"
# These crash on purpose, in a child.
DELIBERATE = {"test_faulthandler_native"}


def run(path, logs, timeout):
    name = "-".join(path.resolve().with_suffix("").parts[-2:])
    target = path
    if path.suffix == ".py" and ROOT / "tests" in path.resolve().parents:
        target = py_compile.compile(str(path), doraise=True)
    argv = ["valgrind", "--num-callers=20", "--fair-sched=yes",
            "--trace-children=yes",
            "--trace-children-skip=*/python3*,/bin/*,/usr/bin/*,/sbin/*,"
            "/usr/sbin/*",
            f"--suppressions={ROOT}/tests/memcheck.supp",
            f"--log-file={logs}/{name}.%p.vg", str(EXE), str(target)]
    env = dict(os.environ, APYTHON_MALLOC="libc", PYTHONHASHSEED="0")
    with open(logs / f"{name}.out", "wb") as out:
        try:
            subprocess.run(argv, env=env, cwd=ROOT, stdin=subprocess.DEVNULL,
                           stdout=out, stderr=subprocess.STDOUT,
                           timeout=timeout)
            timed_out = False
        except subprocess.TimeoutExpired:
            timed_out = True
    errors = 0
    for log in logs.glob(f"{name}.*.vg"):
        text = log.read_text(errors="replace")
        summary = re.findall(r"ERROR SUMMARY: (\d+) errors", text)
        command = re.search(r"Command: (\S+)", text)
        if command and "apython" not in command[1]:
            summary = ["0"]
        # A process that died has no summary: count what it did report.
        count = int(summary[-1]) if summary else len(
            re.findall(r"Invalid (?:read|write|free)|uninitialised", text))
        errors += count
        if not count:
            log.unlink()
    return path, errors, timed_out


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("-j", "--jobs", type=int, default=os.cpu_count() or 1)
    ap.add_argument("--timeout", type=int, default=900)
    ap.add_argument("--keep", type=Path, help="keep the logs in this directory")
    ap.add_argument("files", nargs="*", type=Path)
    opts = ap.parse_args()
    if not EXE.exists():
        sys.exit(f"{EXE.name} is missing: make NO_INT_FREELIST=1 {EXE.name}")
    files = opts.files or [
        p for d in ("tests", "tests/cpython")
        for p in sorted((ROOT / d).glob("test_*.py"))
        if p.stem not in DELIBERATE]
    logs = opts.keep or Path(tempfile.mkdtemp(prefix="apython-memcheck."))
    logs.mkdir(parents=True, exist_ok=True)
    bad = 0
    with cf.ThreadPoolExecutor(opts.jobs) as pool:
        for path, errors, timed_out in pool.map(
                lambda p: run(p, logs.resolve(), opts.timeout), files):
            if errors or timed_out:
                bad += 1
                print(f"{path}: {errors} errors"
                      + (", timed out" if timed_out else ""), flush=True)
    print(f"memcheck: {len(files)} programs, {bad} with errors or timed out"
          + (f"; logs in {logs}" if bad else ""))
    if not bad and not opts.keep:
        shutil.rmtree(logs)
    return bad != 0


if __name__ == "__main__":
    sys.exit(main())
