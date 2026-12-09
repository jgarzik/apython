#!/usr/bin/env python3
"""Properties of the LINKED binary that no source-level check can see.

Each of these has to be read off the ELF file, because the thing that
breaks it is one object among 276 -- or the linker's default:

- GNU_STACK is not executable.  One object with no .note.GNU-stack section
  is enough for ld to mark the whole process stack RWE (src/dtoa_tables.asm,
  a generated file that never included macros.inc, did exactly that).
- Every object in the build directory carries .note.GNU-stack, so the above
  cannot come back through a new generated or hand-written file, and every
  .text* section in it (.text.unlikely included) is executable.
- No text relocations (DT_TEXTREL / FLAGS TEXTREL).
- A GNU_RELRO segment exists.
- Every DEF_FUNC / DEF_FUNC_BARE / DEF_FUNC_LOCAL in src/ became a sized
  STT_FUNC symbol (GLOBAL, or LOCAL through NASM's `static`):
  GDB's function boundaries, align_probe's CFG walk and perf all rely on it.
- No unused `extern`.  NASM leaves an extern nothing references out of the
  object, so an extern is unused when its name is missing from the object's
  undefined symbols AND from the file's own code.  The first catches uses
  through header macros and %+-pasted names; the second keeps externs used
  only under a variant's %ifdef, which this build did not assemble.

Usage: python3 tests/binary_probe.py   (APYTHON=binary, APYTHON_OBJDIR=dir)
"""
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BINARY = os.environ.get("APYTHON", os.path.join(ROOT, "apython"))
OBJDIR = os.environ.get("APYTHON_OBJDIR", os.path.join(ROOT, "build", "default"))


def readelf(*args):
    return subprocess.check_output(["readelf", "-W"] + list(args),
                                   text=True, stderr=subprocess.DEVNULL)


def check_segments(errors):
    out = readelf("-l", BINARY)
    stack = [l for l in out.splitlines() if l.split()[:1] == ["GNU_STACK"]]
    if not stack:
        errors.append("no GNU_STACK program header (stack defaults to executable)")
    elif "E" in stack[0].split()[-2]:
        errors.append("GNU_STACK is executable: " + " ".join(stack[0].split()))
    if not any(l.split()[:1] == ["GNU_RELRO"] for l in out.splitlines()):
        errors.append("no GNU_RELRO segment")
    for line in out.splitlines():
        parts = line.split()
        if parts[:1] == ["LOAD"]:
            # Flags sit right before Align (last field): e.g. "R E" or "RW" or "RWE"
            m = re.search(r"\s([R ][W ][E ])\s+0x[0-9a-fA-F]+\s*$", line)
            flags = m.group(1) if m else ""
            if "W" in flags and "E" in flags:
                errors.append("W^X violation (writable+executable LOAD): " + " ".join(parts))


def check_textrel(errors):
    out = readelf("-d", BINARY)
    has_bind_now = False
    for line in out.splitlines():
        if "TEXTREL" in line:
            errors.append("text relocation: " + " ".join(line.split()))
        if "(BIND_NOW)" in line or ("(FLAGS)" in line and "BIND_NOW" in line) \
                or ("(FLAGS_1)" in line and "NOW" in line):
            has_bind_now = True
    if not has_bind_now:
        errors.append("no BIND_NOW / Full RELRO dynamic flag (link with -Wl,-z,relro,-z,now)")


def check_objects(errors):
    if not os.path.isdir(OBJDIR):
        errors.append(f"object directory not found: {OBJDIR}")
        return 0
    n = 0
    for dirpath, _, filenames in os.walk(OBJDIR):
        for fn in filenames:
            if not fn.endswith(".o"):
                continue
            n += 1
            path = os.path.join(dirpath, fn)
            secs = readelf("-S", path)
            if ".note.GNU-stack" not in secs:
                errors.append("no .note.GNU-stack: " + os.path.relpath(path, ROOT))
            # A code section NASM was never told about (one used before
            # ASM_INIT declared it) assembles as non-executable data, and
            # the first branch into it faults.
            for line in secs.splitlines():
                m = re.search(r"\]\s+(\.text\S*)\s+PROGBITS\s+\S+\s+\S+\s+\S+\s+\S+\s+(\S+)", line)
                if m and "X" not in m.group(2):
                    errors.append(f"{m.group(1)} is not executable: "
                                  + os.path.relpath(path, ROOT))
    return n


def check_func_symbols(errors):
    sized = set()
    for line in readelf("-s", BINARY).splitlines():
        parts = line.split()
        if len(parts) >= 8 and parts[3] == "FUNC" and parts[2] != "0":
            sized.add(parts[7])
    # A name a %macro pastes together (`DEF_FUNC math_%1`) is not a symbol,
    # and a function that is DEF_FUNC in one build variant and a bare
    # `global X:function` alias of another function in the rest (dict_get_str
    # outside EXC_STRICT) is unsized on purpose.
    aliases = set()
    wanted = {}
    for dirpath, _, filenames in os.walk(os.path.join(ROOT, "src")):
        for fn in filenames:
            if not fn.endswith(".asm"):
                continue
            path = os.path.join(dirpath, fn)
            for n, line in enumerate(open(path), 1):
                m = re.match(r"^DEF_FUNC(?:_BARE_LOCAL|_BARE|_LOCAL)?\s+(\w+)([^,;]*)", line)
                if m and "%" not in m.group(2):
                    wanted[m.group(1)] = f"{os.path.relpath(path, ROOT)}:{n}"
                m = re.match(r"^\s*global\s+(\w+):function\s*(;.*)?$", line)
                if m:
                    aliases.add(m.group(1))
    for name, where in sorted(wanted.items()):
        if name not in sized and name not in aliases:
            errors.append(f"no sized FUNC symbol for {name} ({where})")
    return len(wanted)


EXTERN = re.compile(r"^\s*extern\s+(.*?)\s*$")
TOKEN = re.compile(r"[A-Za-z_.$?@][A-Za-z0-9_.$?@]*")


def check_unused_externs(errors):
    n = 0
    src = os.path.join(ROOT, "src")
    for dirpath, _, filenames in os.walk(src):
        for fn in filenames:
            if not fn.endswith(".asm"):
                continue
            path = os.path.join(dirpath, fn)
            obj = os.path.join(OBJDIR, os.path.relpath(path, src)[:-4] + ".o")
            if not os.path.exists(obj):
                continue
            und = {l.split()[-1] for l in readelf("-s", obj).splitlines()
                   if " UND " in l and len(l.split()) >= 8}
            lines = open(path).read().split("\n")
            refs = set()
            decls = []
            in_block = 0
            for i, line in enumerate(lines, 1):
                code = line.split(";", 1)[0]
                st = code.strip()
                if st.startswith(("%macro", "%if")):
                    in_block += 1
                elif st.startswith(("%endmacro", "%endif")):
                    in_block = max(0, in_block - 1)
                m = EXTERN.match(code)
                if m:
                    if not in_block:
                        decls += [(i, x.strip()) for x in m.group(1).split(",")
                                  if x.strip() and "%" not in x and ":" not in x]
                    continue
                refs.update(TOKEN.findall(code))
            for i, name in decls:
                n += 1
                if name not in und and name not in refs:
                    errors.append(f"unused extern {name}"
                                  f" ({os.path.relpath(path, ROOT)}:{i})")
    return n


# Instructions past baseline x86-64 (SSE2).  The tree's floor is x86-64-v2,
# and each of these three is used on purpose: roundsd (SSE4.1) for
# floor/ceil/trunc, popcnt for the compiler's stack-effect count, and tzcnt
# on a value already known nonzero -- where a pre-BMI1 CPU decodes it as
# `rep bsf` and gets the same answer.  Another x86-64-v2 instruction joins
# the set in the commit that first uses it, with the measurement that
# justifies it; an x86-64-v3 one never does.  See doc/x86-64.md.
ISA_ALLOWED = {"roundsd", "popcnt", "tzcnt"}
ISA_BEYOND = re.compile(
    r"^(?:v[a-z0-9]+|round(?:ss|sd|ps|pd)|popcnt|lzcnt|tzcnt|crc32|ptest|"
    r"pcmp[ei]str[im]|pcmpeqq|pcmpgtq|pmin[su][bwd]|pmax[su][bwd]|pmulld|"
    r"pmuldq|packusdw|pshufb|palignr|phadd[wd]|phsub[wd]|pabs[bwd]|psign[bwd]|"
    r"pmaddubsw|pmulhrsw|p?blendv?(?:b|w|ps|pd)|pextr[bdq]|pinsr[bdq]|"
    r"pmov[zs]x[bwdq]+|insertps|extractps|dpp[sd]|mpsadbw|phminposuw|"
    r"movntdqa|lddqu|movddup|movs[hl]dup|haddp[sd]|hsubp[sd]|addsubp[sd]|"
    r"andn|bextr|blsr|blsi|blsmsk|bzhi|pdep|pext|shlx|shrx|sarx|rorx|mulx|"
    r"adcx|adox|movbe|aes[a-z]+|pclmulqdq|sha[0-9a-z]+|rdrand|rdseed|"
    r"xbegin|xend|xabort|xtest)$")


def check_isa(errors):
    out = subprocess.run(["objdump", "-d", "--no-show-raw-insn", BINARY],
                         capture_output=True, text=True, check=True).stdout
    seen = {}
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) < 2 or not parts[0].strip().endswith(":"):
            continue
        mn = parts[1].split()[0] if parts[1].split() else ""
        if ISA_BEYOND.match(mn) and mn not in ISA_ALLOWED:
            seen.setdefault(mn, parts[0].strip().rstrip(":"))
    for mn, addr in sorted(seen.items()):
        errors.append(f"instruction not in ISA_ALLOWED: {mn}"
                      f" (first at 0x{addr}); see doc/x86-64.md")
    return len(ISA_ALLOWED)


def _parse_db_table(path, label):
    txt = open(os.path.join(ROOT, path)).read()
    m = re.search(rf"^{label}:\s*\n((?:\s*db\s+[^\n]+\n)+)", txt, re.M)
    if not m:
        return None
    vals = []
    for line in m.group(1).splitlines():
        code = line.split(";")[0].strip()
        if code.startswith("db "):
            vals.extend(int(x.strip(), 0) for x in code[3:].split(","))
    return vals


def _parse_dq_table(path, label):
    txt = open(os.path.join(ROOT, path)).read()
    m = re.search(rf"^{label}:\s*\n((?:\s*dq\s+[^\n]+\n)+)", txt, re.M)
    if not m:
        return None
    vals = []
    for line in m.group(1).splitlines():
        code = line.split(";")[0].strip()
        if code.startswith("dq "):
            vals.append(code[3:].strip())
    return vals


def check_opcode_tables(errors):
    """Keep cq_stride, cd_base_op/cd_cache_bytes, opcode_table, and opcode_names in sync."""
    cq_stride = _parse_db_table("src/opcodes/load_ic.asm", "cq_stride")
    cd_base = _parse_db_table("src/pyo/code.asm", "cd_base_op")
    cd_cache = _parse_db_table("src/pyo/code.asm", "cd_cache_bytes")
    op_tbl = _parse_dq_table("src/eval.asm", "opcode_table")
    op_names = _parse_dq_table("src/eval.asm", "opcode_names")
    for name, tbl in (("cq_stride", cq_stride), ("cd_base_op", cd_base),
                      ("cd_cache_bytes", cd_cache), ("opcode_table", op_tbl),
                      ("opcode_names", op_names)):
        if not tbl or len(tbl) != 256:
            errors.append(f"opcode table {name} missing or not 256 entries")
            return
    for op in range(256):
        if cd_base[op] != 0:
            expected = 2 + cd_cache[op]
            if cq_stride[op] != expected:
                errors.append(
                    f"cq_stride[{op}] ({op_tbl[op]}) = {cq_stride[op]}, "
                    f"expected {expected} (2 + cd_cache_bytes[{op}])"
                )
        if op_tbl[op] != "op_unimplemented" and op_names[op] == "opn_unknown":
            errors.append(
                f"opcode_names[{op}] ({op_tbl[op]}) is opn_unknown"
            )


def main():
    if not os.path.exists(BINARY):
        print(f"binary probe: binary not found: {BINARY}", file=sys.stderr)
        return 1
    errors = []
    check_segments(errors)
    check_textrel(errors)
    nobj = check_objects(errors)
    nfunc = check_func_symbols(errors)
    next_ = check_unused_externs(errors)
    check_isa(errors)
    check_opcode_tables(errors)
    if errors:
        for e in errors:
            print("  " + e)
        print(f"FAIL binary probe: {len(errors)} problem(s)")
        return 1
    print(f"PASS binary probe: stack non-exec, Full RELRO, W^X, no TEXTREL,"
          f" {nobj} objects noted, {nfunc} functions sized,"
          f" {next_} externs used, ISA within x86-64-v2")
    return 0


if __name__ == "__main__":
    sys.exit(main())
