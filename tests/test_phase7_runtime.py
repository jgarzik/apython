import pickle
import sys
import traceback
import subprocess

# 1. method-wrapper.__call__.__call__
def _null(f):
    return f
@_null.__call__.__call__
def f():
    return 42
print("mw_call:", f())

# 2. AttributeError.__reduce__ omits obj (GH-103352)
ae = AttributeError("msg", name="foo", obj=object())
ae2 = pickle.loads(pickle.dumps(ae))
print("ae_pickle:", ae2.args, ae2.name, ae2.obj)

# 3. UnicodeError mutated attributes & UnicodeTranslateError
u = UnicodeEncodeError("baz", "xxxxx", 1, 5, "foo")
print("ue1:", str(u))
u.end = 2
print("ue2:", str(u))
u.end = 5
u.reason = 12345678901234567890
u.encoding = 4000
u.start = 1000
print("ue3:", str(u))

ut = UnicodeTranslateError("xxxx", 1, 5, "foo")
print("ut1:", str(ut))
ut.end = 2
print("ut2:", str(ut))

# 4. Generator doesn't retain caller's exception across yield (bpo-28884)
def gen_exc():
    try:
        raise ValueError("inner")
    except ValueError:
        yield 1
    yield sys.exception()
g = gen_exc()
try:
    raise IndexError("outer")
except IndexError:
    print("gen1:", next(g))
print("gen2:", next(g))

# Generator without yield still sees caller's exception after inner except
def gen_no_yield():
    before = type(sys.exception()).__name__
    try:
        raise ValueError
    except ValueError:
        during = type(sys.exception()).__name__
    after = type(sys.exception()).__name__
    yield (before, during, after)
g2 = gen_no_yield()
try:
    raise IndexError
except IndexError:
    print("gen_ny:", next(g2))

# 5. sys.setrecursionlimit rejects limit <= current recursion depth
try:
    sys.setrecursionlimit(1)
    print("srl: BAD")
except RecursionError:
    print("srl: RecursionError")

# 6. PEP 626 lineno after unmatched except
def other_except():
    try:
        1 / 0
    except TypeError:
        pass
try:
    other_except()
except ZeroDivisionError as e:
    tb = e.__traceback__.tb_next
    print("pep626_rel:", tb.tb_frame.f_lineno - tb.tb_frame.f_code.co_firstlineno)

# 7. -X no_debug_ranges suppresses traceback carets
out = subprocess.run(
    [sys.executable, "-X", "no_debug_ranges", "-c",
     "import traceback\ntry:\n    x = 1 / 0\nexcept ZeroDivisionError:\n    traceback.print_exc()"],
    capture_output=True, text=True
)
print("no_debug_ranges_lines:", len(out.stderr.splitlines()), "^" in out.stderr)
