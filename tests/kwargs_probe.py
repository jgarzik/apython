#!/usr/bin/env python3
"""Differential keyword-argument rejection probe across builtins and core modules.

Calls every module-level callable with a bogus keyword argument and compares
rejection against CPython.  Any callable that CPython rejects with TypeError
but apython silently accepts (returns without raising) fails the probe.
"""
import os
import subprocess
import sys

MODULES = [
    "builtins",
    "math",
    "cmath",
    "operator",
    "sys",
    "time",
    "gc",
    "unicodedata",
    "stat",
    "heapq",
    "bisect",
    "zlib",
    "itertools",
    "functools",
    "posix",
    "signal",
    "_thread",
    "_opcode",
    "_weakref",
    "_abc",
]

# Callables whose side effects or interactive/exit behavior make blind calling unsafe.
SKIP = {
    ("builtins", "exit"),
    ("builtins", "quit"),
    ("builtins", "help"),
    ("builtins", "input"),
    ("builtins", "breakpoint"),
    ("builtins", "license"),
    ("builtins", "credits"),
    ("builtins", "copyright"),
    ("builtins", "print"),
    ("sys", "exit"),
    ("sys", "breakpointhook"),
    ("sys", "__breakpointhook__"),
    ("posix", "_exit"),
    ("posix", "abort"),
    ("posix", "fork"),
    ("posix", "forkpty"),
    ("posix", "kill"),
    ("posix", "killpg"),
    ("posix", "setsid"),
    ("signal", "alarm"),
    ("signal", "pause"),
    ("signal", "raise_signal"),
    ("_thread", "exit"),
    ("_thread", "interrupt_main"),
}

PROBE_CODE = r"""
import importlib, json, sys

mods = json.loads(sys.argv[1])
skip = set(tuple(x) for x in json.loads(sys.argv[2]))
results = {}

for mname in mods:
    try:
        mod = importlib.import_module(mname)
    except Exception:
        continue
    for attr in sorted(dir(mod)):
        if (mname, attr) in skip:
            continue
        if attr.startswith("__") and attr.endswith("__") and attr not in ("__import__", "__build_class__"):
            continue
        obj = getattr(mod, attr, None)
        if not callable(obj):
            continue
        # Skip exception classes and ABCs/pure-Python classes that accept **kwargs via __init_subclass__
        if isinstance(obj, type) and issubclass(obj, BaseException):
            continue
        key = f"{mname}.{attr}"
        try:
            obj(_apython_bogus_kw_=1)
            results[key] = "ACCEPTED"
        except TypeError:
            results[key] = "TypeError"
        except Exception as e:
            results[key] = type(e).__name__

print(json.dumps(results))
"""


def run_probe(python_bin):
    import json
    proc = subprocess.run(
        [python_bin, "-c", PROBE_CODE, json.dumps(MODULES), json.dumps(sorted(SKIP))],
        capture_output=True,
        text=True,
        timeout=30,
    )
    if proc.returncode != 0:
        sys.stderr.write(f"kwargs_probe: {python_bin} exited {proc.returncode}\n{proc.stderr}\n")
        sys.exit(1)
    return json.loads(proc.stdout)


def main():
    apython = os.environ.get("APYTHON", "./apython")
    cpython = os.environ.get("CPYTHON", os.path.expanduser("~/tmp/cpython-build/python"))
    if not os.path.exists(cpython):
        cpython = sys.executable

    cp = run_probe(cpython)
    ap = run_probe(apython)

    bad = []
    checked = 0
    for key, cp_res in sorted(cp.items()):
        if key not in ap:
            continue
        checked += 1
        ap_res = ap[key]
        if cp_res == "TypeError" and ap_res == "ACCEPTED":
            bad.append(key)

    if bad:
        print(f"FAIL kwargs_probe: {len(bad)}/{checked} callables accepted bogus kwargs:")
        for k in bad:
            print(f"  {k}")
        sys.exit(1)
    print(f"PASS kwargs_probe: {checked} callables checked against CPython, 0 bogus kwarg acceptances")


if __name__ == "__main__":
    main()
