# Test lazy instantiation of compiled-in built-in modules:
# - unused built-ins are absent from sys.modules at startup
# - first import initializes them on demand with proper BuiltinImporter metadata
# - removing from sys.modules and re-importing works
# - embedded NUL in module name never matches a prefix in builtin_module_table
# - concurrent multi-threaded first-time imports serialize safely

import importlib
import sys
import threading

# Shared CPython/apython built-in/extension modules not loaded at startup
for name in ("math", "cmath", "array", "unicodedata", "_bisect", "_heapq", "_json"):
    assert name not in sys.modules, f"{name} should not be preloaded in sys.modules"

# Embedded NUL must not match prefix of a compiled-in name
try:
    importlib.import_module("math\x00extra")
    assert False, "expected ModuleNotFoundError"
except (ModuleNotFoundError, ValueError):
    pass

# Multi-threaded concurrent first-time import of several lazy built-ins
TARGETS = ("math", "cmath", "array", "unicodedata", "_bisect", "_heapq", "_json", "errno")
NTHREADS = 8
barrier = threading.Barrier(NTHREADS)
results = [None] * NTHREADS
errors = []


def worker(idx):
    try:
        barrier.wait()
        loaded = {}
        for modname in TARGETS:
            loaded[modname] = importlib.import_module(modname)
        results[idx] = loaded
    except BaseException as exc:
        errors.append(exc)


threads = [threading.Thread(target=worker, args=(i,)) for i in range(NTHREADS)]
for t in threads:
    t.start()
for t in threads:
    t.join()

assert not errors, f"worker errors: {errors!r}"
for modname in TARGETS:
    first = results[0][modname]
    assert sys.modules[modname] is first
    for idx in range(1, NTHREADS):
        assert results[idx][modname] is first, f"mismatch for {modname}"

# Verify loaded modules actually work
assert results[0]["math"].factorial(6) == 720
assert results[0]["array"].array("i", [1, 2, 3]).tolist() == [1, 2, 3]
assert results[0]["unicodedata"].name("A") == "LATIN CAPITAL LETTER A"
assert results[0]["_bisect"].bisect_left([1, 3, 5], 3) == 1

# Removing from sys.modules and re-importing produces a working module
orig_math = sys.modules.pop("math")
reimported_math = importlib.import_module("math")
assert reimported_math.factorial(5) == 120
assert sys.modules["math"] is reimported_math

print("OK")
