#!/bin/bash
# Standard-library benchmarks: apython against CPython on the same .pyc, each
# case timed in-process (best of five, setup and startup excluded) by
# tests/bench_stdlib.py.  Any case below the floor is listed at the end and
# makes the run exit 1.
#
# The interpreter harnesses cannot see a slow native module or a pure-Python
# stand-in: their loops never leave the eval loop.  This one measures what a
# program does with the library -- file I/O, pickle, struct, csv, decimal,
# datetime, re, logging -- where a stand-in can be 50x behind CPython's C.
#
# The run diffs both interpreters' result for a case before it times it.
#
# Usage: bash tests/run_stdlib_bench.sh [CASE...]
#   FLOOR=0.95  the speedup a case must reach (apython faster when > 1.00)
#   PIN=2       CPU both interpreters run on (empty: unpinned).  On a hybrid
#               part, an unpinned run lands on P- and E-cores at random.
set -u
cd "$(dirname "$0")/.."
APYTHON=${APYTHON:-./apython}
PYTHON=${PYTHON:-python3}
FLOOR=${FLOOR:-0.95}
PIN=${PIN-2}
RUN=()
if [ -n "$PIN" ] && command -v taskset >/dev/null; then RUN=(taskset -c "$PIN"); fi
BD=$(mktemp -d "${TMPDIR:-/tmp}/apython-stdlib-bench.XXXXXX")
trap 'rm -rf "$BD"' EXIT
cp tests/bench_stdlib.py "$BD/"
"$PYTHON" -m py_compile "$BD/bench_stdlib.py"
PYC=$(ls "$BD/__pycache__/bench_stdlib."*.pyc)

if [ $# -gt 0 ]; then CASES="$*"; else CASES=$("$PYTHON" "$PYC" --list); fi

# Read each producer's bytes with the other interpreter before timing.
for c in $CASES; do
    [[ $c == pickle_* ]] || continue
    "$PYTHON" "$PYC" --write-pickle "$BD/cpython.pkl" &&
    "$APYTHON" "$PYC" --check-pickle "$BD/cpython.pkl" &&
    "$APYTHON" "$PYC" --write-pickle "$BD/apython.pkl" &&
    "$PYTHON" "$PYC" --check-pickle "$BD/apython.pkl" || exit 1
    break
done

printf "%-24s %9s %9s %8s\n" "case (best ms)" "apython" "cpython" "speedup"
slow=""; bad=0
for c in $CASES; do
    e=$("${RUN[@]}" "$PYTHON" "$PYC" "$c" 2>&1)
    a=$("${RUN[@]}" "$APYTHON" "$PYC" "$c" 2>&1)
    er=$(sed -n 1p <<<"$e"); ar=$(sed -n 1p <<<"$a")
    if [ "$er" != "$ar" ] || [ "$(wc -l <<<"$a")" -ne 2 ]; then
        printf "%-24s DIFF cpython=[%s] apython=[%s]\n" "$c" \
               "$(head -c 200 <<<"$e")" "$(head -c 200 <<<"$a")"
        bad=1; continue
    fi
    ct=$(sed -n 2p <<<"$e"); at=$(sed -n 2p <<<"$a")
    sp=$("$PYTHON" -c "print('%.2f' % ($ct / max($at, 0.001)))")
    printf "%-24s %9s %9s %7sx\n" "$c" "$at" "$ct" "$sp"
    if "$PYTHON" -c "import sys; sys.exit(0 if $sp < $FLOOR else 1)"; then
        slow="$slow $c(${sp}x)"
    fi
done
echo
if [ -n "$slow" ]; then echo "BELOW ${FLOOR}x:$slow"; bad=1; fi
[ "$bad" -eq 0 ] && echo "all cases agree and reach ${FLOOR}x"
exit "$bad"
