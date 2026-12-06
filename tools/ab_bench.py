#!/usr/bin/env python3
"""A/B wall-clock harness for two apython binaries.

Runs A and B interleaved over the same .pyc files, pinned to one core, and
reports the minimum of N runs per case in microseconds with interpreter
startup subtracted, then the total, the geometric mean of B/A, and the
outliers.  See doc/x86-64.md, "Measuring a change".

usage: ab_bench.py A B [-n N] [-c CPU] [-q] DIR-or-PYC...

A DIR contributes every __pycache__/*.cpython-312.pyc under it; the bench
directories tests/run_core_bench.sh and tests/run_macro_bench.sh leave in
$TMPDIR are the usual arguments.  A case named `empty` measures startup.
PYTHONHASHSEED defaults to 0 so that string hashing is the same in every
run; pick CPU from the performance cores on a hybrid machine.
"""
import os, sys, time, subprocess, glob, math, argparse

ap = argparse.ArgumentParser()
ap.add_argument("a"); ap.add_argument("b")
ap.add_argument("paths", nargs="+")
ap.add_argument("-n", type=int, default=15, help="runs per binary per case")
ap.add_argument("-c", type=int, default=2, help="CPU to pin to")
ap.add_argument("-q", action="store_true", help="summary only")
args = ap.parse_args()

os.environ.setdefault("PYTHONHASHSEED", "0")


def run(binary, pyc):
    t0 = time.perf_counter_ns()
    rc = subprocess.run([binary, pyc], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        preexec_fn=lambda: os.sched_setaffinity(0, {args.c})).returncode
    t = (time.perf_counter_ns() - t0) / 1000.0
    if rc != 0:
        # A binary that dies early would otherwise be reported as a speed-up.
        sys.exit("ab_bench: %s %s exited with status %d" % (binary, pyc, rc))
    return t

pycs = []
for p in args.paths:
    if os.path.isdir(p):
        pycs += sorted(glob.glob(os.path.join(p, "__pycache__", "*.cpython-312.pyc")))
    else:
        pycs.append(p)
empty = [p for p in pycs if os.path.basename(p).startswith("empty.")]
pycs = [p for p in pycs if not os.path.basename(p).startswith("empty.")]
if not pycs:
    sys.exit("ab_bench: no .pyc cases under %s" % " ".join(args.paths))

def best(pyc, n):
    a = []; b = []
    for i in range(n):
        if i & 1:
            b.append(run(args.b, pyc)); a.append(run(args.a, pyc))
        else:
            a.append(run(args.a, pyc)); b.append(run(args.b, pyc))
    return min(a), min(b)

sa, sb = best(empty[0], max(args.n, 21)) if empty else (0.0, 0.0)
print("startup: A=%.0fus B=%.0fus" % (sa, sb))
ta = tb = 0.0; logs = []
rows = []
for pyc in pycs:
    a, b = best(pyc, args.n)
    a -= sa; b -= sb
    name = os.path.basename(pyc).split(".")[0]
    if a <= 0 or b <= 0:
        # No longer than startup itself: there is no ratio to take.
        print("%-18s A=%9.0f B=%9.0f  at or below startup, left out" % (name, a, b))
        continue
    ta += a; tb += b
    r = b / a
    logs.append(math.log(r))
    rows.append((name, a, b, r))
    if not args.q:
        print("%-18s A=%9.0f B=%9.0f  B/A=%.3f" % (name, a, b, r)); sys.stdout.flush()
if not rows:
    sys.exit("ab_bench: every case ran at or below startup time")
print("TOTAL A=%.1fms B=%.1fms  B/A=%.4f  geomean B/A=%.4f" %
      (ta / 1000, tb / 1000, tb / ta, math.exp(sum(logs) / len(logs))))
worst = sorted(rows, key=lambda r: -r[3])[:5]
bestr = sorted(rows, key=lambda r: r[3])[:5]
print("slowest for B:", ", ".join("%s %.3f" % (r[0], r[3]) for r in worst))
print("fastest for B:", ", ".join("%s %.3f" % (r[0], r[3]) for r in bestr))
