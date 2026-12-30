#!/bin/bash
# Run Valgrind Helgrind over the free-threaded runtime test corpus.
# Requires a binary built with `make HELGRIND=1 NO_INT_FREELIST=1` and runs
# with APYTHON_MALLOC=libc so recycled pool blocks do not mask races.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if ! command -v valgrind >/dev/null 2>&1; then
    echo "helgrind_probe: SKIP (valgrind not installed)"
    exit 0
fi

APYTHON="${APYTHON:-./apython-no-int-freelist-helgrind}"
if [ ! -x "$APYTHON" ]; then
    echo "helgrind_probe: $APYTHON not found; run \`make HELGRIND=1 NO_INT_FREELIST=1\` first" >&2
    exit 1
fi
VARIANT_NAME="$(basename "$APYTHON")"
if [ "$VARIANT_NAME" = "apython" ]; then
    FLAG_FILE="build/default/.flags"
else
    FLAG_FILE="build/${VARIANT_NAME#apython-}/.flags"
fi
if ! grep -q -- '-DHELGRIND' "$FLAG_FILE" 2>/dev/null; then
    echo "helgrind_probe: $APYTHON was not built with HELGRIND=1 ($FLAG_FILE)" >&2
    exit 1
fi

TESTS=(
    tests/test_thread_basic.py
    tests/test_thread_lock.py
    tests/test_thread_parallel.py
    tests/test_thread_races.py
    tests/test_thread_ic.py
    tests/test_thread_stw_detach.py
    tests/test_dict_eq_threaded.py
    tests/test_lru_cache_threaded.py
    tests/test_gc_finalizer_shard_race.py
    tests/test_thread_helgrind_regressions.py
    tests/test_subinterpreters.py
)

if [ $# -gt 0 ]; then
    TESTS=("$@")
fi

JOBS="${HELGRIND_JOBS:-4}"
TMPDIR="$(mktemp -d /tmp/apython-helgrind-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

run_one() {
    local t="$1"
    local name
    name="$(basename "$t" .py)"
    local log="$TMPDIR/$name.log"
    local status="$TMPDIR/$name.rc"
    # Fair scheduling: otherwise a thread that spins can keep Valgrind's one
    # run lock for good, and the thread it waits for never runs.
    if APYTHON_MALLOC=libc timeout 900 valgrind --tool=helgrind \
            --fair-sched=yes \
            --history-level=approx \
            --error-exitcode=42 \
            --log-file="$log" \
            "$APYTHON" "$t" >/dev/null 2>&1; then
        echo 0 >"$status"
    else
        echo $? >"$status"
    fi
}

running=0
for t in "${TESTS[@]}"; do
    run_one "$t" &
    running=$((running + 1))
    if [ "$running" -ge "$JOBS" ]; then
        wait -n || true
        running=$((running - 1))
    fi
done
wait || true

FAIL=0
for t in "${TESTS[@]}"; do
    name="$(basename "$t" .py)"
    log="$TMPDIR/$name.log"
    rc="$(cat "$TMPDIR/$name.rc" 2>/dev/null || echo 1)"
    summary="$(grep 'ERROR SUMMARY:' "$log" 2>/dev/null | tail -1 | sed 's/.*ERROR SUMMARY: //')"
    if [ "$rc" -eq 0 ]; then
        printf "  PASS  %-36s (%s)\n" "$name" "$summary"
    else
        printf "  FAIL  %-36s (rc=%d, %s)\n" "$name" "$rc" "${summary:-no summary}"
        grep -A 18 -E 'Possible data race|lock order' "$log" | head -40 >&2 || true
        FAIL=1
    fi
done

exit "$FAIL"
