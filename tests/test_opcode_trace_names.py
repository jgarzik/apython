"""Regression test for -t opcode trace names on specialized/fused opcodes.

CALL_TYPE_PLAIN (29), CALL_TYPE_INIT (34), and CALL_LIST_APPEND_POP (222)
previously pointed at opn_unknown in opcode_names, printing '???' under -t.
"""
import subprocess
import sys

if sys.implementation.name == "apython":
    code = (
        "class A:\n"
        "    pass\n"
        "class B:\n"
        "    def __init__(self, x):\n"
        "        self.x = x\n"
        "def f():\n"
        "    out = []\n"
        "    for i in range(6):\n"
        "        A()\n"
        "        B(i)\n"
        "        out.append(i)\n"
        "    return len(out)\n"
        "assert f() == 6\n"
    )
    res = subprocess.run(
        [sys.executable, "-t", "-c", code],
        capture_output=True,
        text=True,
        check=True,
    )
    combined = res.stdout + res.stderr
    assert "???" not in combined, f"unknown opcode in -t trace:\n{combined[:400]}"

print("ok")
