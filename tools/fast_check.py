#!/usr/bin/env python3
"""Parallel differential check: the test loop of tests/run_tests.sh, fast.

tests/run_tests.sh runs every tests/test_*.py under CPython and apython one
after the other and diffs the output; it takes minutes.  This runs the same
comparison on a thread pool and caches CPython's output by the test's
content and the oracle's version, so a per-commit check takes seconds.  It
does not replace run_tests.sh: the selftests, lint and probes run only there.

    python3 tools/fast_check.py [-j N] [NAME...]

A NAME selects tests whose file name contains it.  Exit status is 1 when any
test differs, crashes, or XPASSes an entry of tests/known_failures.txt.

Like run_tests.sh, apython runs the CPython-compiled .pyc, so every test is
byte-compiled first: a test with no .pyc would otherwise be skipped silently.
Tests that import from tests/srcpkg share its __pycache__, so they run one at
a time after the rest.
"""
import argparse
import concurrent.futures as cf
import hashlib
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TESTS = ROOT / "tests"
TIMEOUT = 60
ORACLE_VMEM = 8 << 30   # as run_tests.sh: absurd allocations must fail
CACHE = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) \
    / "apython-fast-check"


def cap_vmem():
    import resource
    resource.setrlimit(resource.RLIMIT_AS, (ORACLE_VMEM, ORACLE_VMEM))


def run(argv, oracle=False):
    try:
        # stdin is /dev/null on both sides: a test that adopts fd 0 (as
        # socket(fileno=...) does) would otherwise see whatever the caller's
        # stdin is, and the cached oracle output outlives that caller.
        p = subprocess.run(argv, cwd=ROOT, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=TIMEOUT,
                           preexec_fn=cap_vmem if oracle else None)
        out = p.stdout
    except subprocess.TimeoutExpired as e:
        out = (e.stdout or b"") + b"\n<timeout>"
    # run_tests.sh compares $(...) captures, which drop trailing newlines.
    return out.decode("utf-8", "replace").rstrip("\n")


def expected(test, python, tag):
    exp = TESTS / "expected" / (test.stem + ".txt")
    if exp.exists():
        return exp.read_bytes().decode("utf-8", "replace").rstrip("\n")
    key = hashlib.sha256(tag + test.read_bytes()).hexdigest()
    hit = CACHE / key
    if hit.exists():    # bytes: read_text() would turn a "\r\n" into "\n"
        return hit.read_bytes().decode("utf-8")
    out = run([python, str(test.relative_to(ROOT))], oracle=True)
    CACHE.mkdir(parents=True, exist_ok=True)
    tmp = hit.with_suffix(".tmp%d" % os.getpid())
    tmp.write_bytes(out.encode("utf-8", "surrogatepass"))
    tmp.replace(hit)
    return out


def known_failures():
    known = set()
    for line in (TESTS / "known_failures.txt").read_text().splitlines():
        if line and not line.startswith("#"):
            known.add(line.split()[0])
    return known


def check(test, apython, python, tag, known):
    pyc = TESTS / "__pycache__" / (test.stem + ".cpython-312.pyc")
    if not pyc.exists():
        return test.stem, "FAIL", "no .pyc generated"
    want = expected(test, python, tag)
    got = run([apython, str(pyc.relative_to(ROOT))])
    same = want == got
    if test.stem in known:
        return (test.stem, "FAIL", "XPASS: remove from known_failures.txt") \
            if same else (test.stem, "XFAIL", "")
    if same:
        return test.stem, "PASS", ""
    return test.stem, "FAIL", diff(want, got)


def diff(want, got):
    import difflib
    lines = list(difflib.unified_diff(want.splitlines(), got.splitlines(),
                                      "cpython", "apython", lineterm="", n=1))
    return "\n".join(lines[:40])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-j", "--jobs", type=int,
                    default=max(1, (os.cpu_count() or 2) - 2))
    ap.add_argument("names", nargs="*")
    args = ap.parse_args()
    apython = os.environ.get("APYTHON", str(ROOT / "apython"))
    python = os.environ.get("PYTHON", "python3")
    tag = subprocess.check_output([python, "-VV"]).strip() + b"\0"

    tests = sorted(TESTS.glob("test_*.py"))
    if args.names:
        tests = [t for t in tests if any(n in t.name for n in args.names)]
    helpers = [p for p in TESTS.glob("*.py") if not p.name.startswith("test_")]
    subprocess.run([python, "-m", "py_compile",
                    *(str(p.relative_to(ROOT)) for p in helpers + tests)],
                   cwd=ROOT, stderr=subprocess.DEVNULL)
    for d in (TESTS / "srcpkg").rglob("__pycache__"):
        for f in d.iterdir():
            f.unlink()

    serial = [t for t in tests if b"srcpkg" in t.read_bytes()]
    pool = [t for t in tests if t not in serial]
    known = known_failures()
    results = []
    with cf.ThreadPoolExecutor(args.jobs) as ex:
        results += ex.map(lambda t: check(t, apython, python, tag, known),
                          pool)
    for t in serial:
        results.append(check(t, apython, python, tag, known))

    counts = {}
    for name, status, detail in sorted(results):
        counts[status] = counts.get(status, 0) + 1
        if status == "FAIL":
            print("FAIL %s\n%s\n" % (name, detail))
    print(" ".join("%s=%d" % kv for kv in sorted(counts.items())))
    return 1 if counts.get("FAIL") else 0


if __name__ == "__main__":
    sys.exit(main())
