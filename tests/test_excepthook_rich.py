"""Regression tests for rich sys.__excepthook__ formatting (suggestions, EG, stderr=None, tb attach)."""
import io
import sys


def capture_excepthook(exc, tb=None):
    buf = io.StringIO()
    old = sys.stderr
    sys.stderr = buf
    try:
        sys.__excepthook__(type(exc), exc, exc.__traceback__ if tb is None else tb)
    finally:
        sys.stderr = old
    return buf.getvalue()


# 1. NameError suggestion through sys.__excepthook__
def f_name():
    blech = 1
    return bluch


try:
    f_name()
except NameError as e:
    out = capture_excepthook(e)
    assert "Did you mean: 'blech'?" in out, out


# 2. AttributeError suggestion through sys.__excepthook__
class Thing:
    blech = 1


try:
    Thing().bluch
except AttributeError as e:
    out = capture_excepthook(e)
    assert "Did you mean: 'blech'?" in out, out


# 3. ExceptionGroup formatting through sys.__excepthook__
try:
    raise ExceptionGroup("eg", [ValueError("v1"), KeyError("k2")])
except ExceptionGroup as e:
    out = capture_excepthook(e)
    assert "ExceptionGroup: eg (2 sub-exceptions)" in out, out
    assert "ValueError: v1" in out, out
    assert "KeyError: 'k2'" in out, out


# 4. sys.stderr = None returns silently
old = sys.stderr
sys.stderr = None
try:
    res = sys.__excepthook__(ValueError, ValueError("ignored"), None)
    assert res is None
finally:
    sys.stderr = old


# 5. Passing explicit tb attaches it when exc.__traceback__ is None
try:
    1 / 0
except ZeroDivisionError as z:
    tb = z.__traceback__

fresh = ValueError("detached")
assert fresh.__traceback__ is None
out = capture_excepthook(fresh, tb=tb)
assert "ZeroDivisionError" not in out and "ValueError: detached" in out, out
assert "1 / 0" in out, out

print("OK")
