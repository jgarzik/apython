#!/bin/bash
# format_oom_probe.sh - does format() survive a body that fails to build?
#
# format_apply_spec builds a body (format_float_body, the grouping and locale
# passes, the printf precision pad) and then pads it.  Each of those returns
# 0 with an exception pending when an allocation fails, and the padding stage
# used to read ob_size through that 0: a segfault on out-of-memory, where
# CPython raises MemoryError.
#
# Nothing in the tree can make an allocation fail on demand, so this makes
# the failure happen under gdb: it stops right after the call, sets rax to 0,
# raises MemoryError with set_exception, and lets the workload carry on.  The
# workload must then print "raised MemoryError" and "alive".
#
# Skips where gdb is absent.
TESTDIR="$(cd "$(dirname "$0")" && pwd)"
APYTHON="${APYTHON:-$TESTDIR/../apython}"
command -v gdb >/dev/null 2>&1 || { echo "format oom: SKIP (no gdb)"; exit 0; }
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

objdump -d --no-show-raw-insn "$APYTHON" > "$WORK/dis.txt"

# after_call FUNC CALLEE -> the address of the instruction after the first
# `call CALLEE` inside FUNC (or any of FUNC's local labels).
after_call() {
    awk -v fn="$1" -v callee="$2" '
        /^[0-9a-f]+ <[^>]+>:$/ {
            name = $2; sub(/^</, "", name); sub(/>:$/, "", name)
            sub(/\..*/, "", name); infn = (name == fn); next }
        want { sub(/:$/, "", $1); print $1; exit }
        infn && $2 == "call" && $NF == "<" callee ">" { want = 1 }
    ' "$WORK/dis.txt"
}

FAIL=0
N=0
probe() {   # FUNC CALLEE PYTHON-EXPRESSION
    local addr
    addr=$(after_call "$1" "$2")
    if [ -z "$addr" ]; then
        echo "format oom: FAIL (no call to $2 in $1)"
        FAIL=1
        return
    fi
    printf 'try:\n    print(%s)\nexcept BaseException as e:\n    print("raised", type(e).__name__)\nprint("alive")\n' \
        "$3" > "$WORK/t.py"
    out=$(env -i LD_BIND_NOW=1 gdb -q -batch -nx \
        -ex "break *0x$addr" -ex "run $WORK/t.py" \
        -ex 'set $rax = 0' \
        -ex 'call (void)((void(*)(void*,char*))set_exception)(&exc_MemoryError_type, "forced")' \
        -ex 'delete' -ex 'continue' \
        --args "$APYTHON" 2>&1)
    N=$((N + 1))
    if ! grep -q '^raised MemoryError$' <<<"$out" || ! grep -q '^alive$' <<<"$out"; then
        echo "format oom: FAIL after $2 in $1 ($3)"
        grep -E 'SIG|raised|alive|Error' <<<"$out" | head -5 | sed 's/^/    /'
        FAIL=1
    fi
}

probe format_apply_spec format_float_body 'format(1.5, "10.2f")'
probe fs_printf_precision str_alloc_bytes '"%.5d" % 3'
probe fs_apply_grouping format_group_body 'format(1234567, ",")'
probe fs_apply_grouping format_locale_body 'format(1234, "n")'

[ "$FAIL" -eq 0 ] && echo "format oom: $N forced failures, each raised MemoryError"
exit "$FAIL"
