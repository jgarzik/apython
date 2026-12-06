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

# Verify binary was built with HELGRIND=1
if ! grep -q -- '-DHELGRIND' build/.flags 2>/dev/null; then
    echo "helgrind_probe: rebuild with HELGRIND=1 NO_INT_FREELIST=1 first" >&2
    exit 1
fi

TESTS=(
    tests/test_thread_basic.py
    tests/test_thread_lock.py
    tests/test_thread_parallel.py
    tests/test_thread_races.py
    tests/test_thread_ic.py
    tests/test_thread_stw_detach.py
    tests/test_thread_ffi_callbacks.py
    tests/test_dict_eq_threaded.py
    tests/test_lru_cache_threaded.py
    tests/test_gc_finalizer_shard_race.py
)

if [ -f tests/test_thread_helgrind_regressions.py ]; then
    TESTS+=(tests/test_thread_helgrind_regressions.py)
fi

if [ $# -gt 0 ]; then
    TESTS=("$@")
fi

TMPDIR="$(mktemp -d /tmp/apython-helgrind-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

FAIL=0
for t in "${TESTS[@]}"; do
    name="$(basename "$t" .py)"
    log="$TMPDIR/$name.log"
    if APYTHON_MALLOC=libc valgrind --tool=helgrind \
            --history-level=approx \
            --error-exitcode=42 \
            --log-file="$log" \
            ./apython "$t" >/dev/null 2>&1; then
        summary="$(grep 'ERROR SUMMARY:' "$log" | tail -1 | sed 's/.*ERROR SUMMARY: //')"
        printf "  PASS  %-36s (%s)\n" "$name" "$summary"
    else
        rc=$?
        summary="$(grep 'ERROR SUMMARY:' "$log" | tail -1 | sed 's/.*ERROR SUMMARY: //')"
        printf "  FAIL  %-36s (rc=%d, %s)\n" "$name" "$rc" "${summary:-no summary}"
        grep -A 18 -E 'Possible data race|lock order' "$log" | head -40 >&2 || true
        FAIL=1
    fi
done

exit "$FAIL"
