"""Differential tests for Batch 2 Unlocker 8:
- BaseException.__setstate__, SyntaxError.print_file_and_line, delattr(exc, '__traceback__')
- except* fixes: mixing except/except*, break/continue/return in except* outside loop/func,
  catching ExceptionGroup with except* -> TypeError, bad split() -> TypeError, falsy EG subclass
- FileIO._blksize
- weakref.__callback__ & weakproxy item assign/del, arithmetic/index/next/reversed
- property subclass __doc__, getter docstring pickup, __set_name__ arity
- compile(..., optimize=0/1/2) + := and del syntax diagnostics
"""

import io
import sys
import tempfile
import weakref

# 1. BaseException.__setstate__, SyntaxError.print_file_and_line, delattr __traceback__
e = Exception("hi")
e.__setstate__({"a": 1, "b": 2})
assert e.a == 1 and e.b == 2
e.__setstate__(None)
try:
    e.__setstate__(123)
    assert False
except TypeError:
    pass

se = SyntaxError("bad")
assert se.print_file_and_line is None

ie = IndexError("x")
for attr in ("__traceback__", "__cause__", "__context__", "__suppress_context__"):
    try:
        delattr(ie, attr)
        assert False, f"expected TypeError for delattr {attr}"
    except TypeError:
        pass
print("exc_ok")

# 2. except* fixes
for src in (
    "try:\n    pass\nexcept ValueError:\n    pass\nexcept* TypeError:\n    pass\n",
    "try:\n    pass\nexcept* ValueError:\n    pass\nexcept TypeError:\n    pass\n",
):
    try:
        compile(src, "<t>", "exec")
        assert False, f"expected SyntaxError for mixed except/except*"
    except SyntaxError:
        pass

for src in (
    "def _f():\n    try:\n        pass\n    except* ValueError:\n        break\n",
    "def _f():\n    try:\n        pass\n    except* ValueError:\n        continue\n",
    "def _f():\n    try:\n        pass\n    except* ValueError:\n        return\n",
):
    try:
        compile(src, "<t>", "exec")
        assert False
    except SyntaxError as err:
        assert "cannot appear in an except* block" in str(err), str(err)

for catch_spec in (ExceptionGroup, (ValueError, ExceptionGroup)):
    try:
        try:
            raise ExceptionGroup("eg", [ValueError(1)])
        except* catch_spec:
            pass
        assert False
    except TypeError:
        pass

if sys.implementation.name == "apython" or sys.version_info >= (3, 12, 9):
    class BadSplitEG(ExceptionGroup):
        def split(self, cond):
            return 123

    try:
        try:
            raise BadSplitEG("eg", [ValueError(1)])
        except* ValueError:
            pass
        assert False
    except TypeError:
        pass

class FalsyEG(ExceptionGroup):
    def __bool__(self):
        return False

matched = []
try:
    raise FalsyEG("eg", [ValueError(1)])
except* ValueError as eg:
    matched.append(len(eg.exceptions))
    # break/continue inside a loop inside except* is valid
    c = 0
    for i in range(5):
        if i == 0:
            continue
        if i == 4:
            break
        c += 1
    assert c == 3
assert matched == [1], matched

# Multithreaded __class__ swap must not corrupt refcounts
import threading
class _MT_A:
    pass
class _MT_B:
    pass
_mt_obj = _MT_A()
def _mt_work():
    for _ in range(500):
        _mt_obj.__class__ = _MT_B
        type(_mt_obj)
        _mt_obj.__class__ = _MT_A
        type(_mt_obj)
_ts = [threading.Thread(target=_mt_work) for _ in range(4)]
for _t in _ts:
    _t.start()
for _t in _ts:
    _t.join()
assert type(_mt_obj) in (_MT_A, _MT_B)
print("except_star_ok")

# 3. FileIO._blksize
with tempfile.NamedTemporaryFile() as tf:
    f = io.FileIO(tf.name, "rb")
    assert isinstance(f._blksize, int) and f._blksize > 0
    f.close()
print("fileio_ok")

# 4. weakref.__callback__ & weakproxy ops
class Box:
    def __init__(self, v):
        self.v = v
        self.d = {"a": 1}
    def __getitem__(self, k): return self.d[k]
    def __setitem__(self, k, v): self.d[k] = v
    def __delitem__(self, k): del self.d[k]
    def __add__(self, o): return self.v + o
    def __floordiv__(self, o): return self.v // o
    def __matmul__(self, o): return self.v * o * 10
    def __index__(self): return self.v
    def __iter__(self): return self
    def __next__(self):
        self.v += 1
        return self.v
    def __reversed__(self): return iter([3, 2, 1])

cb = lambda r: None
b = Box(7)
r = weakref.ref(b, cb)
assert r.__callback__ is cb
r2 = weakref.ref(b)
assert r2.__callback__ is None

p = weakref.proxy(b)
p["x"] = 42
assert p["x"] == 42
del p["x"]
assert "x" not in b.d
assert p + 3 == 10
assert p + 1.5 == 8.5
assert p // 2 == 3
assert (p @ 2) == 140
assert [10, 20, 30, 40, 50, 60, 70, 80][p] == 80
assert list(reversed(p)) == [3, 2, 1]
assert next(p) == 8
del b
assert r.__callback__ is None
print("weakref_ok")

# 5. property subclass __doc__ & __set_name__ arity
class SubProp(property):
    pass

class SlottedProp(property):
    __slots__ = ("foo",)

def _g(self):
    """Getter doc"""
    return 1

def _g_nodoc(self):
    return 2

sp = SubProp(_g)
assert sp.__doc__ == "Getter doc", repr(sp.__doc__)
assert SubProp(doc="explicit").__doc__ == "explicit"
slp_empty = SlottedProp()
assert slp_empty.__doc__ is None
slp_nd = SlottedProp(_g_nodoc)
assert slp_nd.__doc__ is None
slp_ex = SlottedProp(doc="dropped")
assert slp_ex.__doc__ is None
try:
    SlottedProp(_g)
    assert False
except AttributeError:
    pass

try:
    property().__set_name__(int)
    assert False
except TypeError:
    pass
print("property_ok")

# 6. compile(..., optimize=0/1/2) + syntax diagnostics
c0 = compile("def f():\n    'doc'\n    assert False\n", "<t>", "exec", optimize=0)
c1 = compile("def f():\n    'doc'\n    assert False\n", "<t>", "exec", optimize=1)
c2 = compile("def f():\n    'doc'\n    assert False\n", "<t>", "exec", optimize=2)
ns0, ns1, ns2 = {}, {}, {}
exec(c0, ns0); exec(c1, ns1); exec(c2, ns2)
assert ns0["f"].__doc__ == "doc"
try:
    ns0["f"]()
    assert False
except AssertionError:
    pass
assert ns1["f"].__doc__ == "doc"
assert ns1["f"]() is None
assert ns2["f"].__doc__ is None
assert ns2["f"]() is None

try:
    compile("(a, b := 1)", "<t>", "exec")
except SyntaxError:
    pass

try:
    compile("(a, b) := 1", "<t>", "exec")
    assert False
except SyntaxError as err:
    assert "cannot use assignment expressions with tuple" in str(err), str(err)

try:
    compile("[x for x in (y := [1, 2])]", "<t>", "exec")
    assert False
except SyntaxError as err:
    assert "iterable" in str(err), str(err)

try:
    compile("[x := 1 for x in [1]]", "<t>", "exec")
    assert False
except SyntaxError as err:
    assert "rebind" in str(err), str(err)

try:
    compile("del 1", "<t>", "exec")
    assert False
except SyntaxError as err:
    assert "cannot delete literal" in str(err), str(err)

try:
    compile("'''unterminated", "<t>", "exec")
    assert False
except SyntaxError as err:
    assert "unterminated triple-quoted string literal" in str(err), str(err)

print("compiler_ok")
print("ALL_OK")
