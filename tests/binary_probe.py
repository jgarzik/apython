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


def check_textrel(errors):
    out = readelf("-d", BINARY)
    for line in out.splitlines():
        if "TEXTREL" in line:
            errors.append("text relocation: " + " ".join(line.split()))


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
    if errors:
        for e in errors:
            print("  " + e)
        print(f"FAIL binary probe: {len(errors)} problem(s)")
        return 1
    print(f"PASS binary probe: stack non-exec, RELRO, no TEXTREL,"
          f" {nobj} objects noted, {nfunc} functions sized,"
          f" {next_} externs used")
    return 0


if __name__ == "__main__":
    sys.exit(main())
