#!/usr/bin/env python3
"""Binary-level CFG rsp-alignment probe over ./apython.

Walks the intra-function control-flow graph of every STT_FUNC symbol in the
linked binary (via `readelf -sW` + `objdump -d`) so expanded NASM macros,
DEF_FUNC_BARE functions, symbolic frame sizes, and mid-function push/pop
sequences are all verified at the actual machine-instruction level.

Rules:
- Direct `@plt` calls and indirect `call *reg` calls MUST have `rsp % 16 == 0`
  (0 violations allowed).
- Remaining internal-call unpaired-push functions ratchet two-way against
  `tests/align_floor.txt` (re-record with `--record` when fixing entries).
"""
import bisect
from collections import deque
import os
import re
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FLOOR_PATH = os.path.join(ROOT, "tests", "align_floor.txt")
BINARY = os.environ.get("APYTHON", os.path.join(ROOT, "apython"))

# Register-preserving internal helpers (`;; ABI: preserve`) intentionally
# invoked from macros that push an odd number of scratch registers; they do
# not use aligned SSE or PLT.  Auto-discovered from docblocks in src/.
def find_preserve_helpers():
    found = set()
    src_root = os.path.join(ROOT, "src")
    for dirpath, _, filenames in os.walk(src_root):
        for fn in filenames:
            if not fn.endswith(".asm"):
                continue
            lines = open(os.path.join(dirpath, fn)).read().splitlines()
            for i, line in enumerate(lines):
                m = re.match(r"^DEF_FUNC(?:_LOCAL|_BARE)?\s+(\w+)", line)
                if not m:
                    continue
                j = i - 1
                while j >= 0:
                    s = lines[j].strip()
                    if not s or s.startswith(("global ", "extern ", "align ")) \
                            or re.match(r"^\w+\s+equ\b", s) \
                            or (s.startswith(";") and not s.startswith(";;")):
                        j -= 1
                        continue
                    break
                while j >= 0 and lines[j].startswith(";;"):
                    if re.match(r"^;;\s*ABI:\s*preserve\b", lines[j]):
                        found.add(m.group(1))
                        break
                    j -= 1
    return frozenset(found)


PRESERVE_HELPERS = find_preserve_helpers()

SKIP_FUNCS = frozenset((
    "main",
    "deregister_tm_clones",
    "register_tm_clones",
    "frame_dummy",
))


def find_handlers():
    ev = open(os.path.join(ROOT, "src", "eval.asm")).read()
    handlers = {
        "eval_dispatch",
        "eval_hook_thunk",
        "eval_exception_unwind",
        "eval_s1_spill_dispatch",
        "eval_s1_hook_thunk",
    }
    for tbl in ("opcode_table", "opcode_table_s1"):
        m = re.search(r"^%s:(.*?)(?:\n\S|\Z)" % tbl, ev, re.M | re.S)
        if m:
            handlers |= set(re.findall(r"dq\s+(op_\w+)", m.group(1)))
    return handlers


def read_stt_funcs(binary):
    out = subprocess.check_output(["readelf", "-sW", binary], text=True)
    syms = []
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 8 and parts[3] == "FUNC":
            addr = int(parts[1], 16)
            size = int(parts[2], 0)
            name = parts[7]
            if size > 0 and not name.startswith("_") and name not in SKIP_FUNCS:
                syms.append((addr, addr + size, name))
    syms.sort()
    return syms


def disassemble(binary):
    out = subprocess.check_output(
        ["objdump", "-d", "--no-show-raw-insn", binary], text=True
    )
    insns = []
    for line in out.splitlines():
        m = re.match(r"^\s+([0-9a-f]+):\s+(.+)$", line)
        if m:
            insns.append((int(m.group(1), 16), m.group(2).strip()))
    return insns


def scan(binary):
    handlers = find_handlers()
    syms = read_stt_funcs(binary)
    all_insns = disassemble(binary)
    addrs = [a for a, _ in all_insns]

    plt_bad = []
    indirect_bad = []
    internal_bad = {}
    checked_calls = 0

    for start, end, name in syms:
        lo = bisect.bisect_left(addrs, start)
        hi = bisect.bisect_left(addrs, end)
        insns = all_insns[lo:hi]
        if not insns:
            continue
        addr2idx = {a: i for i, (a, _) in enumerate(insns)}
        init_p = 0 if name in handlers else 8
        seen = {}
        q = deque([(0, init_p)])

        while q:
            i, p = q.popleft()
            if i >= len(insns) or i in seen:
                continue
            seen[i] = p
            addr, ins = insns[i]
            op = ins.split()[0]
            np = p

            if op in ("push", "pushq"):
                np = (p + 8) & 15
            elif op in ("pop", "popq"):
                np = (p - 8) & 15
            elif op in ("sub", "add") and "%rsp" in ins:
                mm = re.search(r"\$(0x[0-9a-f]+|[0-9]+),%rsp", ins)
                if mm:
                    val = int(mm.group(1), 0)
                    np = (p + val) & 15 if op == "sub" else (p - val) & 15
                else:
                    continue
            elif op == "and" and "%rsp" in ins:
                if re.search(r"\$(0xfffffffffffffff0|-0x10),%rsp", ins):
                    np = 0
            elif op == "leave":
                np = init_p
            elif op == "mov" and ins.endswith(",%rsp"):
                if "%rbp,%rsp" in ins:
                    np = (init_p + 8) & 15
                else:
                    continue
            elif op in ("call", "callq"):
                mm = re.search(r"callq?\s+([0-9a-f]+)\s+<([^>]+)>", ins)
                if mm and int(mm.group(1), 16) in addr2idx:
                    q.append((i + 1, np))
                    continue
                checked_calls += 1
                if p != 0:
                    if not mm:
                        indirect_bad.append((name, hex(addr), ins))
                    else:
                        tgt = mm.group(2)
                        if "@plt" in tgt:
                            plt_bad.append((name, hex(addr), tgt))
                        elif tgt not in PRESERVE_HELPERS:
                            internal_bad.setdefault(name, []).append(
                                (hex(addr), tgt)
                            )

            if op in ("ret", "retq", "ud2", "hlt"):
                continue
            if op in ("jmp", "jmpq"):
                mm = re.search(r"jmpq?\s+([0-9a-f]+)\s+<", ins)
                if mm and int(mm.group(1), 16) in addr2idx:
                    q.append((addr2idx[int(mm.group(1), 16)], np))
                continue
            if op.startswith("j"):
                mm = re.search(r"\s+([0-9a-f]+)\s+<", ins)
                if mm and int(mm.group(1), 16) in addr2idx:
                    q.append((addr2idx[int(mm.group(1), 16)], np))
                q.append((i + 1, np))
                continue
            q.append((i + 1, np))

    return len(syms), checked_calls, plt_bad, indirect_bad, internal_bad


def load_floor():
    if not os.path.exists(FLOOR_PATH):
        return set()
    out = set()
    for line in open(FLOOR_PATH):
        s = line.split("#", 1)[0].strip()
        if s:
            out.add(s)
    return out


def write_floor(names):
    with open(FLOOR_PATH, "w") as f:
        f.write(
            "# Functions with internal-call rsp-parity mismatches found by\n"
            "# tests/align_probe.py (all @plt and indirect calls must be 0).\n"
            "# Two-way ratchet: new entries fail, fixed entries fail until\n"
            "# re-recorded with:\n"
            "#   python3 tests/align_probe.py --record\n"
        )
        for name in sorted(names):
            f.write(name + "\n")


def main():
    if not shutil.which("objdump") or not shutil.which("readelf"):
        print("align probe: SKIP (no objdump/readelf)")
        return 0
    if not os.path.exists(BINARY):
        print(f"align probe: binary not found: {BINARY}", file=sys.stderr)
        return 1

    nfuncs, ncalls, plt_bad, indirect_bad, internal_bad = scan(BINARY)

    if plt_bad:
        print("FAIL align probe: misaligned @plt call(s):")
        for name, addr, tgt in plt_bad:
            print(f"  {name} ({addr}): {tgt}")
    if indirect_bad:
        print("FAIL align probe: misaligned indirect call(s):")
        for name, addr, ins in indirect_bad:
            print(f"  {name} ({addr}): {ins}")
    if plt_bad or indirect_bad:
        return 1

    if "--record" in sys.argv:
        write_floor(internal_bad.keys())
        print(
            f"align probe: recorded {len(internal_bad)} internal-call floor"
            f" func(s) ({nfuncs} funcs, {ncalls} calls, 0 @plt, 0 indirect)"
        )
        return 0

    floor = load_floor()
    found = set(internal_bad.keys())
    new = sorted(found - floor)
    fixed = sorted(floor - found)

    for name in new:
        addr, tgt = internal_bad[name][0]
        print(f"NEW misaligned func: {name} ({addr}: call {tgt})")
    for name in fixed:
        print(f"FIXED (re-record the floor): {name}")

    if new or fixed:
        print(
            f"FAIL align probe: {nfuncs} funcs, {ncalls} calls,"
            f" 0 @plt, 0 indirect, {len(found)} internal"
            f" (floor {len(floor)}); {len(new)} new, {len(fixed)} fixed"
        )
        return 1

    print(
        f"PASS align probe: {nfuncs} funcs, {ncalls} calls,"
        f" 0 @plt, 0 indirect, {len(found)} internal (floor {len(floor)})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
