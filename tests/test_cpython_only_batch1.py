# Regression tests for behavioral bugs uncovered by auditing @cpython_only tests (batch 1).
import io
import os
import re
import sys
import fcntl
import _io
import _sre
import warnings
import contextlib

INT_MAX = (1 << 31) - 1
INT_MIN = -(1 << 31)

# 1. sys.settrace / sys.setprofile / _settraceallthreads / _setprofileallthreads arity
for name in ("settrace", "setprofile", "_settraceallthreads", "_setprofileallthreads"):
    fn = getattr(sys, name)
    for args in ((), (None, None)):
        try:
            fn(*args)
            print("FAIL arity", name, args)
        except TypeError:
            print("OK arity", name, len(args))

# 2. sys.setrecursionlimit message includes requested limit and current depth
old_limit = sys.getrecursionlimit()
try:
    try:
        sys.setrecursionlimit(1)
        print("FAIL recursionlimit")
    except RecursionError as e:
        m = re.match(
            r"cannot set the recursion limit to [0-9]+ "
            r"at the recursion depth [0-9]+: the limit is too low$",
            str(e),
        )
        print("OK recursionlimit", bool(m))
finally:
    sys.setrecursionlimit(old_limit)

# 3. sys.__unraisablehook__ validates argument type and count
try:
    sys.__unraisablehook__(ValueError(42))
    print("FAIL unraisable wrong type")
except TypeError:
    print("OK unraisable wrong type")

try:
    sys.__unraisablehook__()
    print("FAIL unraisable 0 args")
except TypeError:
    print("OK unraisable 0 args")

# 4. unraisable hook failure routes to sys.stderr, and unraised exc gets traceback
buf = io.StringIO()
def bad_hook(args):
    raise RuntimeError("hook failed")

old_hook = sys.unraisablehook
try:
    sys.unraisablehook = bad_hook
    with contextlib.redirect_stderr(buf):
        class D:
            def __del__(self):
                raise ValueError("from del")
        d = D()
        del d
finally:
    sys.unraisablehook = old_hook

out = buf.getvalue()
print("OK bad_hook stderr",
      "Exception ignored in sys.unraisablehook:" in out
      and "Traceback (most recent call last):" in out
      and "RuntimeError: hook failed" in out)

# 5. warnings: non-str action in filters/defaultaction and non-dict onceregistry -> TypeError
with warnings.catch_warnings():
    warnings.filters = [(None, None, Warning, None, 0)]
    try:
        warnings.warn_explicit("foo", Warning, "bar", 1)
        print("FAIL warnings bad filter action")
    except TypeError:
        print("OK warnings bad filter action")

    warnings.filters = []
    old_da = warnings.defaultaction
    try:
        warnings.defaultaction = None
        try:
            warnings.warn_explicit("foo", Warning, "bar", 1)
            print("FAIL warnings defaultaction None")
        except TypeError:
            print("OK warnings defaultaction None")
    finally:
        warnings.defaultaction = old_da

with warnings.catch_warnings():
    warnings.filterwarnings("once")
    old_or = warnings.onceregistry
    try:
        warnings.onceregistry = None
        try:
            warnings.warn_explicit("foo", Warning, "bar", 1, registry=None)
            print("FAIL warnings onceregistry None")
        except TypeError:
            print("OK warnings onceregistry None")
    finally:
        warnings.onceregistry = old_or

# 6. _sre.unicode_iscased matches (c != c.lower() or c != c.upper())
mismatches = []
for cp in list(range(0x1000)) + [0x10400, 0x10428]:
    c = chr(cp)
    if _sre.unicode_iscased(cp) != (c != c.lower() or c != c.upper()):
        mismatches.append(cp)
print("OK sre unicode_iscased", len(mismatches))

# 7. _sre.template validates template list and group indices
for tmpl, sub in [
    (["", -1, ""], "invalid template"),
    (["", (), ""], "an integer is required"),
    ([], "invalid template"),
    (["a", "b"], "invalid template"),
]:
    try:
        _sre.template("", tmpl)
        print("FAIL sre template", tmpl)
    except TypeError as e:
        print("OK sre template", sub in str(e))

# 8. FileIO fd overflow raises TypeError (not ValueError/OverflowError)
for bad_fd in (INT_MAX + 1, INT_MIN - 1, 1 << 100):
    try:
        _io.FileIO(bad_fd)
        print("FAIL FileIO", bad_fd)
    except TypeError:
        print("OK FileIO TypeError")

# 9. fcntl.fcntl / fcntl.flock fd overflow raises OverflowError
for bad_fd in (INT_MAX + 1, INT_MIN - 1):
    try:
        fcntl.fcntl(bad_fd, 1)
        print("FAIL fcntl", bad_fd)
    except OverflowError:
        print("OK fcntl OverflowError")
    try:
        fcntl.flock(bad_fd, fcntl.LOCK_UN)
        print("FAIL flock", bad_fd)
    except OverflowError:
        print("OK flock OverflowError")

# 10. os.pipe2 flags overflow raises OverflowError
for bad_flags in (INT_MAX + 1, INT_MIN - 1):
    try:
        os.pipe2(bad_flags)
        print("FAIL pipe2", bad_flags)
    except OverflowError:
        print("OK pipe2 OverflowError")
