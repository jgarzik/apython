import copy
import pickle
import sys
import _testcapi

# 1. slice.__hash__
s = slice(1, 5, 2)
assert hash(s) == s.__hash__(), (hash(s), s.__hash__())
assert hash(slice(5)) == slice(5).__hash__()

# 2. slice.indices with bigints
BIG = 2**100
assert slice(None).indices(BIG) == (0, BIG, 1)
assert slice(None, None, -1).indices(BIG) == (BIG - 1, -1, -1)
assert slice(-BIG, BIG, 1).indices(10) == (0, 10, 1)
assert slice(BIG, -BIG, -1).indices(10) == (9, -1, -1)
assert slice(-1, -BIG, -BIG).indices(BIG) == (BIG - 1, 0, -BIG)
assert slice(-1, -BIG - 1, -BIG).indices(BIG) == (BIG - 1, -1, -BIG)
assert slice(5, BIG + 5, 3).indices(BIG) == (5, BIG, 3)
assert slice(-5, None, 1).indices(BIG) == (BIG - 5, BIG, 1)
assert slice(None, -5, -1).indices(BIG) == (BIG - 1, BIG - 5, -1)

class Idx:
    def __init__(self, v):
        self.v = v
    def __index__(self):
        return self.v

assert slice(Idx(1), Idx(BIG), Idx(2)).indices(Idx(BIG)) == (1, BIG, 2)
for bad in (
    lambda: slice(None).indices(-1),
    lambda: slice(None).indices(-BIG),
    lambda: slice(0, 10, 0).indices(5),
):
    try:
        bad()
        assert False, "expected ValueError"
    except ValueError:
        pass

for bad in (
    lambda: slice(0.0, 10, 1).indices(5),
    lambda: slice(0, 10, 1).indices(5.0),
):
    try:
        bad()
        assert False, "expected TypeError"
    except TypeError:
        pass

# 3. bytes / bytearray find/rfind/count/startswith/endswith with >maxsize indices
for tp in (bytes, bytearray):
    b = tp(b"ab")
    assert b.find(b"xxx", sys.maxsize + 1, 0) == -1
    assert b.rfind(b"xxx", sys.maxsize + 1, 0) == -1
    assert b.find(b"a", -sys.maxsize - 2, sys.maxsize + 1) == 0
    assert b.rfind(b"b", -sys.maxsize - 2, sys.maxsize + 1) == 1
    assert b.count(b"a", -sys.maxsize - 2, sys.maxsize + 1) == 1
    assert b.startswith(b"a", -sys.maxsize - 2, sys.maxsize + 1) is True
    assert b.endswith(b"b", -sys.maxsize - 2, sys.maxsize + 1) is True

# 4. bytes / bytearray hex non-ASCII bytes separator
for tp in (bytes, bytearray):
    b = tp(b"\xb9\x01\xef")
    for sep in (b"\xff", b"\x80", "\xff"):
        try:
            b.hex(sep)
            assert False, f"expected ValueError for {sep!r}"
        except ValueError:
            pass

# 5. bytes / bytearray translate(None, None) -> TypeError
for tp in (bytes, bytearray):
    try:
        tp(b"hello").translate(None, None)
        assert False, "expected TypeError"
    except TypeError:
        pass

# 6. nested parens in %(key)s mapping format
assert b"...%(f(o)o)b..." % {b"f(o)o": b"abc", b"foo": b"bar"} == b"...abc..."
assert bytearray(b"...%(f(o)o)b...") % {b"f(o)o": b"abc"} == bytearray(b"...abc...")
assert "...%(f(o)o)s..." % {"f(o)o": "abc", "foo": "bar"} == "...abc..."

# 7. mutating list during bytes() / bytearray() construction
for tp in (bytes, bytearray):
    class X:
        def __index__(self):
            a.clear()
            return 42
    a = [X(), X()]
    assert tp(a) == tp(b"*")

    class Y:
        def __index__(self):
            if len(a) < 1000:
                a.append(self)
            return 42
    a = [Y()]
    assert tp(a) == tp(b"*" * 1000)

# 8. buffer fallback when __index__ raises TypeError
class B(bytes):
    def __index__(self):
        raise TypeError
assert bytes(B(b"foobar")) == b"foobar"
assert bytearray(B(b"foobar")) == bytearray(b"foobar")

# 9. bytearray kwargs & errors without encoding
try:
    bytearray("", errors="ignore")
    assert False, "expected TypeError"
except TypeError:
    pass
assert bytearray(source=b"abcd") == bytearray(b"abcd")

# 10. bytearray __new__, __init__, __alloc__, subclass copy/pickle/fromhex/init_override
ba = bytearray()
assert ba.__alloc__() >= 0
ba += b"x"
assert ba.__alloc__() > len(ba)

def gen():
    for i in range(1, 50):
        yield i
        assert list(ba2) == list(range(1, len(ba2) + 1))
        assert ba2.__alloc__() > len(ba2)

ba2 = bytearray()
ba2.__init__(gen())
assert list(ba2) == list(range(1, 50))
assert ba2.__alloc__() > len(ba2)

class BASub(bytearray):
    pass

class BASubSlots(bytearray):
    __slots__ = ("x", "__dict__")

for cls in (BASub, BASubSlots):
    a = cls(b"abc")
    a.x = 123
    c = copy.copy(a)
    assert c == b"abc" and c.x == 123 and type(c) is cls
    p = pickle.loads(pickle.dumps(a))
    assert p == b"abc" and p.x == 123 and type(p) is cls

class B1(bytearray):
    def __new__(cls, value):
        me = bytearray.__new__(cls, value)
        me.foo = "bar"
        return me

b1 = B1.fromhex("1a2B30")
assert b1 == b"\x1a\x2b\x30" and type(b1) is B1 and b1.foo == "bar"

class SubInit(bytearray):
    def __init__(self, newarg=1, *args, **kwargs):
        bytearray.__init__(self, *args, **kwargs)

si = SubInit(4, b"abcd")
assert si == b"abcd"
si2 = SubInit(4, source=b"abcd")
assert si2 == b"abcd"
si3 = SubInit(newarg=4, source=b"abcd")
assert si3 == b"abcd"

# 11. _testcapi sequence_getitem / sequence_setitem / sequence_delitem
for tp in (bytes, bytearray):
    obj = tp((42,))
    assert _testcapi.sequence_getitem(obj, 0) == 42
    for idx in (-2, 1):
        try:
            _testcapi.sequence_getitem(obj, idx)
            assert False
        except IndexError:
            pass

ba3 = bytearray([1, 2, 3])
_testcapi.sequence_setitem(ba3, 1, 100)
_testcapi.sequence_setitem(ba3, -1, 200)
assert ba3 == bytearray([1, 100, 200])
_testcapi.sequence_delitem(ba3, 0)
assert ba3 == bytearray([100, 200])

ba4 = bytearray(b"hello")
class Boom:
    def __index__(self):
        ba4.clear()
        return 0
try:
    _testcapi.sequence_setitem(ba4, 0, Boom())
    assert False
except IndexError:
    pass

print("PASS")
