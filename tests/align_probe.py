#!/usr/bin/env python3
"""Binary-level CFG rsp-alignment probe over ./apython.

Walks the intra-function control-flow graph of every STT_FUNC symbol in the
linked binary (via `readelf -sW` + `objdump -d`) so expanded NASM macros,
DEF_FUNC_BARE functions, symbolic frame sizes, and mid-function push/pop
sequences are all verified at the actual machine-instruction level.

Rules:
- Direct `@plt` calls and indirect `call *reg` calls MUST have `rsp % 16 == 0`
  (0 violations allowed).
- Remaining internal-call unpaired-push functions ratchet against
  `tests/align_floor.txt`: a new one fails, a fixed one is reported
  (re-record with `--record`).  `--sites` lists every misaligned call as
  `file:line func -> callee`.
- File-local (DEF_FUNC_LOCAL) functions are paired with their END_FUNC
  `.end` label, so they are walked too.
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


def read_funcs(binary):
    """Every function in the binary, as (start, end, name).

    DEF_FUNC / DEF_FUNC_BARE emit a sized STT_FUNC symbol.  DEF_FUNC_LOCAL
    does not: its name is a NOTYPE local of size 0.  END_FUNC always emits
    `name.end`, so a local function's range is its label up to the first
    `name.end` after it.  Without that pairing every file-local helper --
    a third of the functions in the tree -- goes unchecked.
    """
    out = subprocess.check_output(["readelf", "-sW", binary], text=True)
    funcs = []
    funcnames = set()
    locals_ = []
    ends = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) < 8 or not parts[0].endswith(":"):
            continue
        try:
            addr = int(parts[1], 16)
            size = int(parts[2], 0)
        except ValueError:
            continue
        typ, bind, name = parts[3], parts[4], parts[7]
        if typ == "FUNC":
            if size > 0 and not name.startswith("_") \
                    and name not in SKIP_FUNCS:
                funcs.append((addr, addr + size, name))
                funcnames.add(name)
        elif typ == "NOTYPE" and bind == "LOCAL":
            if name.endswith(".end"):
                ends.setdefault(name[:-4], []).append(addr)
            elif "." not in name:
                locals_.append((addr, name))
    for addr, name in locals_:
        if name in funcnames or name not in ends:
            continue
        after = [e for e in ends[name] if e > addr]
        if after:
            funcs.append((addr, min(after), name))
    funcs.sort()
    return funcs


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
    """Walk every function's CFG over global instruction indices.

    A jump may leave the function's own [start, end) range for code that
    belongs to NO function: the cold fragments COLD_BEGIN lays down in
    .text.unlikely.  Those are walked as part of the function that jumped
    there, at the rsp parity it had, so a call on a cold path is checked
    like any other.  A jump into another function is a tail call and ends
    the path.
    """
    handlers = find_handlers()
    syms = read_funcs(binary)
    all_insns = disassemble(binary)
    addrs = [a for a, _ in all_insns]
    addr2g = {a: i for i, a in enumerate(addrs)}
    starts = [s for s, _, _ in syms]

    def owner(addr):
        k = bisect.bisect_right(starts, addr) - 1
        return k if k >= 0 and addr < syms[k][1] else None

    plt_bad = []
    indirect_bad = []
    internal_bad = {}
    checked_calls = 0

    for k, (start, end, name) in enumerate(syms):
        lo = bisect.bisect_left(addrs, start)
        hi = bisect.bisect_left(addrs, end)
        if lo >= hi:
            continue
        init_p = 0 if name in handlers else 8

        def walkable(gi):
            if lo <= gi < hi:
                return True
            return gi < len(addrs) and owner(addrs[gi]) is None

        def target(ins):
            mm = re.search(r"\s([0-9a-f]+)\s+<", ins)
            if not mm:
                return None
            gi = addr2g.get(int(mm.group(1), 16))
            return gi if gi is not None and walkable(gi) else None

        seen = {}
        q = deque([(lo, init_p)])

        while q:
            i, p = q.popleft()
            if i >= len(addrs) or i in seen or not walkable(i):
                continue
            seen[i] = p
            addr, ins = all_insns[i]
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
                if mm:
                    gi = addr2g.get(int(mm.group(1), 16))
                    if gi is not None and lo <= gi < hi:
                        q.append((i + 1, np))   # local subroutine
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
                                (addr, tgt)
                            )

            if op in ("ret", "retq", "ud2", "hlt"):
                continue
            if op in ("jmp", "jmpq"):
                gi = target(ins)
                if gi is not None:
                    q.append((gi, np))
                continue
            if op.startswith("j"):
                gi = target(ins)
                if gi is not None:
                    q.append((gi, np))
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
            "# New entries fail; fixed entries are reported.  Re-record with:\n"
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

    if "--sites" in sys.argv:
        print_sites(internal_bad)
        return 0

    floor = load_floor()
    found = set(internal_bad.keys())
    new = sorted(found - floor)
    fixed = sorted(floor - found)

    for name in new:
        addr, tgt = internal_bad[name][0]
        print(f"NEW misaligned func: {name} ({addr:#x}: call {tgt})")
    # One-way while the backlog is burned down in parallel: a fixed entry
    # is reported, not failed, so independent fixes do not all have to
    # rewrite the floor file.
    for name in fixed:
        print(f"fixed (drop from the floor): {name}")

    if new:
        print(
            f"FAIL align probe: {nfuncs} funcs, {ncalls} calls,"
            f" 0 @plt, 0 indirect, {len(found)} internal"
            f" (floor {len(floor)}); {len(new)} new, {len(fixed)} fixed"
        )
        return 1

    print(
        f"PASS align probe: {nfuncs} funcs, {ncalls} calls,"
        f" 0 @plt, 0 indirect, {len(found)} internal (floor {len(floor)},"
        f" {len(fixed)} fixed)"
    )
    return 0


def def_sites():
    """name -> `file:line` of its DEF_FUNC* in src/."""
    found = {}
    for dirpath, _, filenames in os.walk(os.path.join(ROOT, "src")):
        for fn in filenames:
            if not fn.endswith(".asm"):
                continue
            path = os.path.join(dirpath, fn)
            rel = os.path.relpath(path, ROOT)
            for n, line in enumerate(open(path), 1):
                m = re.match(r"^DEF_FUNC(?:_LOCAL|_BARE)?\s+(\w+)", line)
                if m:
                    found.setdefault(m.group(1), f"{rel}:{n}")
    return found


def print_sites(internal_bad):
    """One `def-file:line func -> callee @ source-line` per misaligned call.

    The source line is DWARF's: for a call a macro expands to, it names the
    macro's line in its .inc, so the function's own DEF_FUNC site leads.
    """
    rows = [(a, name, tgt) for name, v in internal_bad.items() for a, tgt in v]
    rows.sort()
    if not rows:
        return
    out = subprocess.run(
        ["addr2line", "-e", BINARY] + [hex(a) for a, _, _ in rows],
        capture_output=True, text=True, check=True,
    ).stdout.splitlines()
    defs = def_sites()
    fixed = []
    for (a, name, tgt), loc in zip(rows, out):
        loc = loc.split(" ")[0]
        i = loc.rfind("src/")
        loc = loc[i:] if i >= 0 else loc
        fixed.append((a, name, tgt, loc))
    # A function stamped out by a %macro has no DEF_FUNC line of its own;
    # name the .asm file one of its calls came from instead.
    for _, name, _, loc in fixed:
        if name not in defs and ".asm:" in loc:
            defs[name] = loc.split(":")[0] + ":macro"
    for _, name, tgt, loc in fixed:
        print(f"{defs.get(name, '?')} {name} -> {tgt} @ {loc}")


if __name__ == "__main__":
    sys.exit(main())
