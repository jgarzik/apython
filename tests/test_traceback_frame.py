"""Regression tests for PyTracebackObject.tb_frame, GC cycle breaking, and TracebackType()."""
import gc
import sys
import traceback
import types
import weakref


GLOBAL_MAGIC_VALUE = 12345


def inner(x):
    local_blech = x + 1
    raise ValueError("boom")


def outer():
    outer_var = 99
    return inner(outer_var)


# 1. Real frame object captured in tb.tb_frame with identity, locals, globals, builtins, f_back
try:
    outer()
except ValueError as exc:
    tb0 = exc.__traceback__
    tb1 = tb0.tb_next
    tb2 = tb1.tb_next
    assert tb2 is not None and tb2.tb_next is None

    # Identity preserved across attribute reads
    assert tb1.tb_frame is tb1.tb_frame
    assert tb2.tb_frame is tb2.tb_frame

    # Real locals, globals, builtins
    assert tb1.tb_frame.f_locals["outer_var"] == 99
    assert tb2.tb_frame.f_locals["x"] == 99
    assert tb2.tb_frame.f_locals["local_blech"] == 100
    assert tb2.tb_frame.f_globals["GLOBAL_MAGIC_VALUE"] == 12345
    assert "len" in tb2.tb_frame.f_builtins
    assert tb2.tb_frame.f_back is tb1.tb_frame

    # clear_frames empties f_locals
    traceback.clear_frames(tb0)
    assert tb2.tb_frame.f_locals == {}


# 2. NameError suggestions (local, global, builtin, self.<attr>)
def suggest_local():
    blech = 1
    return bluch


try:
    suggest_local()
except NameError as exc:
    txt = "".join(traceback.format_exception(exc))
    assert "Did you mean: 'blech'?" in txt, txt


def suggest_global():
    return GLOBAL_MAGIC_VALU


try:
    suggest_global()
except NameError as exc:
    txt = "".join(traceback.format_exception(exc))
    assert "Did you mean: 'GLOBAL_MAGIC_VALUE'?" in txt, txt


def suggest_builtin():
    return pritn(1)


try:
    suggest_builtin()
except NameError as exc:
    txt = "".join(traceback.format_exception(exc))
    assert "Did you mean: 'print'?" in txt, txt


class Holder:
    def __init__(self):
        self.my_field = 42

    def method(self):
        return my_field


try:
    Holder().method()
except NameError as exc:
    txt = "".join(traceback.format_exception(exc))
    assert "Did you mean: 'self.my_field'?" in txt, txt


# 3. GC collects exc -> tb -> frame -> f_locals -> exc cycle
class Box:
    pass


def make_cycle():
    box = Box()
    wr = weakref.ref(box)
    try:
        1 / 0
    except ZeroDivisionError as e:
        box.exc = e
    return wr


wr = make_cycle()
gc.collect()
assert wr() is None, "traceback/frame/exception cycle leaked"


# 4. types.TracebackType constructor (positional, keyword, negative lasti, errors)
f = sys._getframe()
tb_a = types.TracebackType(None, f, 4, 10)
assert tb_a.tb_next is None
assert tb_a.tb_frame is f
assert tb_a.tb_lasti == 4
assert tb_a.tb_lineno == 10

tb_b = types.TracebackType(tb_next=tb_a, tb_frame=f, tb_lasti=-1, tb_lineno=20)
assert tb_b.tb_next is tb_a
assert tb_b.tb_frame is f
assert tb_b.tb_lasti == -1
assert tb_b.tb_lineno == 20

for bad in [(1, f, 0, 1), (None, 1, 0, 1), (None, f, "x", 1), (None, f, 0, "x")]:
    try:
        types.TracebackType(*bad)
        assert False, f"expected TypeError for {bad!r}"
    except TypeError:
        pass

# 5. PEP 626: RERAISE oparg restores f_lineno, and NO_LOCATION yields f_lineno is None
def in_except():
    try:
        1 / 0
    except Exception:
        1 / 0

try:
    in_except()
except ZeroDivisionError as exc:
    fr = exc.__traceback__.tb_next.tb_frame
    assert fr.f_lineno - fr.f_code.co_firstlineno == 4, (
        fr.f_lineno, fr.f_code.co_firstlineno
    )

def no_loc():
    1 / 0

no_loc.__code__ = no_loc.__code__.replace(co_linetable=b"\xf8\xf8\xf8\xf9\xf8\xf8\xf8")
try:
    no_loc()
except ZeroDivisionError as exc:
    assert exc.__traceback__.tb_next.tb_frame.f_lineno is None

print("OK")
