#!/usr/bin/env python3
"""Emit per-object Makefile dependency rules by tracing %include directives."""
import os
import re
import sys

INCLUDE_RE = re.compile(r'^\s*%include\s+"([^"]+)"', re.MULTILINE)
INC_DIRS = ("src/include", "src/compiler")


def resolve(name, from_path=None):
    if os.path.isfile(name):
        return os.path.normpath(name)
    if from_path is not None:
        p = os.path.join(os.path.dirname(from_path), name)
        if os.path.isfile(p):
            return os.path.normpath(p)
    for d in INC_DIRS:
        p = os.path.join(d, name)
        if os.path.isfile(p):
            return os.path.normpath(p)
    return None


def main():
    if len(sys.argv) < 4:
        sys.exit("usage: gen_deps.py OBJDIR OUTFILE SRCS...")
    objdir = sys.argv[1]
    outfile = sys.argv[2]
    srcs = sys.argv[3:]

    cache = {}

    def deps_of(path, visiting=None):
        if path in cache:
            return cache[path]
        if visiting is None:
            visiting = set()
        if path in visiting:
            return ()
        visiting.add(path)
        found = []
        seen = set()
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                text = f.read()
        except OSError:
            return ()
        for m in INCLUDE_RE.finditer(text):
            inc = resolve(m.group(1), path)
            if inc and inc not in seen:
                seen.add(inc)
                found.append(inc)
                for sub in deps_of(inc, visiting):
                    if sub not in seen:
                        seen.add(sub)
                        found.append(sub)
        visiting.remove(path)
        res = tuple(found)
        cache[path] = res
        return res

    lines = []
    for src in sorted(srcs):
        if not src.startswith("src/") or not src.endswith(".asm"):
            continue
        obj = os.path.join(objdir, src[4:-4] + ".o")
        incs = deps_of(src)
        if incs:
            lines.append(f"{obj}: {' '.join(incs)}\n")

    new_content = "".join(lines)
    try:
        with open(outfile, "r", encoding="utf-8") as f:
            if f.read() == new_content:
                return
    except OSError:
        pass
    os.makedirs(os.path.dirname(outfile), exist_ok=True)
    tmp = outfile + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(new_content)
    os.replace(tmp, outfile)


if __name__ == "__main__":
    main()
