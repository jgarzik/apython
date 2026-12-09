"""Regression test for opt_ir.asm buf_reserve exponential blowup.

Compiling a function with many lined branches jumping to the implicit
`return None` exercises `.rc_dup_loop` in `opt_strip_redundant_nops`.
With the `buf_reserve` delta bug, `k` such branches grew `CompUnit.instrs`
by O(2^k) uninitialized entries and produced huge bytecode/RSS.
"""

def _vmhwm_kib():
    with open("/proc/self/status", "r", encoding="ascii") as f:
        for line in f:
            if line.startswith("VmHWM:"):
                return int(line.split()[1])
    return 0


def build_source(n_branches):
    lines = ["def f(x):"]
    for i in range(n_branches):
        lines.append(f"    if x == {i}:")
        lines.append(f"        y = {i}")
    lines.append("    else:")
    lines.append("        y = -1")
    return "\n".join(lines) + "\n"


rss_before = _vmhwm_kib()

# 20 branches would exceed 2^20 (>1M) uninitialized Instr slots (>32 MiB) under
# the old bug; with the fix, the compiled bytecode is tiny and linear in n.
src = build_source(20)
co = compile(src, "<test_opt_ir_exit_dup>", "exec")
fn_co = [c for c in co.co_consts if hasattr(c, "co_code")][0]
assert len(fn_co.co_code) < 2048, f"unexpected bytecode bloat: {len(fn_co.co_code)} bytes"

ns = {}
exec(co, ns)
for i in range(21):
    assert ns["f"](i) is None

# Also exercise nested ifs (each inner false branch targets the implicit return).
def build_nested(depth):
    lines = ["def g(x):"]
    for i in range(depth):
        indent = "    " * (i + 1)
        lines.append(f"{indent}if x > {i}:")
    lines.append("    " * (depth + 1) + "return x")
    return "\n".join(lines) + "\n"

src2 = build_nested(18)
co2 = compile(src2, "<test_opt_ir_exit_dup_nested>", "exec")
fn_co2 = [c for c in co2.co_consts if hasattr(c, "co_code")][0]
assert len(fn_co2.co_code) < 2048, f"unexpected nested bytecode bloat: {len(fn_co2.co_code)} bytes"

rss_after = _vmhwm_kib()
assert rss_after - rss_before < 32 * 1024, (
    f"excessive RSS growth during compile: {rss_after - rss_before} KiB"
)

ns2 = {}
exec(co2, ns2)
assert ns2["g"](0) is None
assert ns2["g"](17) is None
assert ns2["g"](18) == 18

print("ok")
