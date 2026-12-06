# Regression tests for sys and gc edge cases:
# - sys.exit() tuple unpacking
# - sys.displayhook lost sys.stdout and PRINT_EXPR lost sys.displayhook
# - sys.excepthook non-exception value writes to redirected sys.stderr
# - sys._getframe / sys.getdefaultencoding / sys.getrecursionlimit arity
# - sys.implementation.hexversion
# - sys.flags and sys.version_info disallow instantiation
# - sys.tracebacklimit
# - gc.collect(generation=...) keyword argument
import gc
import io
import subprocess
import sys

# 1. sys.exit tuple unpacking
for arg, exp_code, exp_args in [
    ((42,), 42, (42,)),
    ((1, 2), (1, 2), (1, 2)),
    ((), None, ()),
    (42, 42, (42,)),
    (None, None, ()),
]:
    try:
        sys.exit(arg)
        assert False
    except SystemExit as e:
        assert e.code == exp_code, (arg, e.code, exp_code)
        assert e.args == exp_args, (arg, e.args, exp_args)

# 2. sys.implementation.hexversion
assert sys.implementation.hexversion == sys.hexversion

# 3. Arity checks
for fn, args in [
    (sys.getdefaultencoding, (42,)),
    (sys.getrecursionlimit, (42,)),
    (sys._getframe, (0, 1)),
]:
    try:
        fn(*args)
        assert False, f"{fn} did not raise TypeError"
    except TypeError:
        pass

# 4. sys.flags and sys.version_info disallow instantiation
for obj in (sys.flags, sys.version_info):
    try:
        type(obj)()
        assert False, f"{type(obj)}() did not raise TypeError"
    except TypeError:
        pass

# 5. sys.displayhook lost stdout & PRINT_EXPR lost displayhook
old_stdout = sys.stdout
try:
    sys.stdout = None
    try:
        sys.__displayhook__(42)
        assert False
    except RuntimeError:
        pass
    del sys.stdout
    try:
        sys.__displayhook__(42)
        assert False
    except RuntimeError:
        pass
finally:
    sys.stdout = old_stdout

old_dh = sys.displayhook
try:
    del sys.displayhook
    code = compile("42", "<string>", "single")
    try:
        eval(code)
        assert False
    except RuntimeError:
        pass
finally:
    sys.displayhook = old_dh

# 6. sys.excepthook writes TypeError to redirected sys.stderr
buf = io.StringIO()
old_stderr = sys.stderr
try:
    sys.stderr = buf
    sys.excepthook(ValueError, 42, None)
finally:
    sys.stderr = old_stderr
assert "TypeError: print_exception(): Exception expected for value, int found" in buf.getvalue(), repr(buf.getvalue())

# 7. sys.tracebacklimit
script = """
import sys
sys.tracebacklimit = 2
def f1(): 1 / 0
def f2(): f1()
def f3(): f2()
f3()
"""
p = subprocess.run([sys.executable, "-c", script], capture_output=True, text=True)
lines = p.stderr.strip().splitlines()
assert lines[0] == "Traceback (most recent call last):", lines
assert len(lines) == 4, lines  # header + 2 frames + exc
assert "f2" in lines[1] and "f1" in lines[2], lines

script0 = """
import sys
sys.tracebacklimit = 0
def f1(): 1 / 0
f1()
"""
p0 = subprocess.run([sys.executable, "-c", script0], capture_output=True, text=True)
assert p0.stderr.strip() == "ZeroDivisionError: division by zero", repr(p0.stderr)

# 8. gc.collect(generation=...) keyword argument
assert isinstance(gc.collect(generation=0), int)
assert isinstance(gc.collect(generation=2), int)
try:
    gc.collect(bogus=0)
    assert False
except TypeError:
    pass

print("sys_gc_edges: ok")
