"""Regression tests for specialized CALL of heap types (OP_CALL_TYPE_PLAIN / INIT).

Exercises warm call sites before and after every class/MRO/code mutation that
must invalidate the tp_version-guarded inline cache, plus error exits and
multi-threaded concurrent mutation.
"""

import abc
import threading


def call0(cls):
    return cls()


def call2(cls, a, b):
    return cls(a, b)


# 1. Plain heaptype: warm -> add __init__ -> delete __init__ -> add __new__ -> delete __new__
class Plain:
    pass


for _ in range(5):
    o = call0(Plain)
    assert type(o) is Plain

Plain.__init__ = lambda self: setattr(self, "tag", "added")
for _ in range(5):
    o = call0(Plain)
    assert o.tag == "added"

del Plain.__init__
for _ in range(5):
    o = call0(Plain)
    assert not hasattr(o, "tag")

Plain.__new__ = staticmethod(lambda cls: "custom-new")
for _ in range(5):
    assert call0(Plain) == "custom-new"

del Plain.__new__
for _ in range(5):
    o = call0(Plain)
    assert type(o) is Plain

# Extra arg to plain class must raise TypeError, even on a warm site.
def call1(cls, x):
    return cls(x)


try:
    call1(Plain, 123)
    assert False, "expected TypeError"
except TypeError:
    pass

# 2. Slotted class with and without __init__
class EmptySlots:
    __slots__ = ()


for _ in range(5):
    assert type(call0(EmptySlots)) is EmptySlots


class Pair:
    __slots__ = ("a", "b")

    def __init__(self, a, b):
        self.a = a
        self.b = b


for i in range(5):
    p = call2(Pair, i, i + 10)
    assert (p.a, p.b) == (i, i + 10)

# 3. Inherited __init__ + base mutation + __bases__ rebind
class Base1:
    def __init__(self, a, b):
        self.v = a + b


class Base2:
    def __init__(self, a, b):
        self.v = a * b


class Sub(Base1):
    pass


for _ in range(5):
    assert call2(Sub, 3, 4).v == 7

Base1.__init__ = lambda self, a, b: setattr(self, "v", a - b)
for _ in range(5):
    assert call2(Sub, 10, 4).v == 6

Sub.__bases__ = (Base2,)
for _ in range(5):
    assert call2(Sub, 3, 4).v == 12

# 4. __init__ returning non-None must raise TypeError and release half-built instance
bad_del_count = 0


class BadReturn:
    def __init__(self, a, b):
        self.a = a
        return a + b

    def __del__(self):
        global bad_del_count
        bad_del_count += 1


def make_bad(cls, a, b):
    return cls(a, b)


for _ in range(5):
    try:
        make_bad(BadReturn, 1, 2)
        assert False, "expected TypeError"
    except TypeError as e:
        assert "__init__() should return None" in str(e)
assert bad_del_count == 5

# 5. __init__ raising must propagate and release half-built instance
raise_del_count = 0


class RaisingInit:
    def __init__(self, a, b):
        self.a = a
        if b < 0:
            raise ValueError("neg")
        self.b = b

    def __del__(self):
        global raise_del_count
        raise_del_count += 1


def make_raising(cls, a, b):
    return cls(a, b)


for _ in range(5):
    obj = make_raising(RaisingInit, 1, 2)
    assert obj.b == 2
raise_del_count = 0
for _ in range(4):
    try:
        make_raising(RaisingInit, 1, -1)
        assert False, "expected ValueError"
    except ValueError as e:
        assert str(e) == "neg"
assert raise_del_count == 4

# 6. Dynamic __init__.__code__ rebinding on warm site
class RebindCode:
    def __init__(self, a, b):
        self.res = a + b


def alt_init(self, a, b):
    self.res = a * 100 + b


def make_rebind(a, b):
    return RebindCode(a, b)


for _ in range(5):
    assert make_rebind(2, 3).res == 5
RebindCode.__init__.__code__ = alt_init.__code__
for _ in range(5):
    assert make_rebind(2, 3).res == 203

# 7. __abstractmethods__ set/clear (both frozenset and mutable set)
class MaybeAbstract:
    pass


def make_ma():
    return MaybeAbstract()


for _ in range(5):
    assert type(make_ma()) is MaybeAbstract

MaybeAbstract.__abstractmethods__ = frozenset({"foo"})
for _ in range(3):
    try:
        make_ma()
        assert False, "expected TypeError for abstract class"
    except TypeError:
        pass

MaybeAbstract.__abstractmethods__ = frozenset()
for _ in range(5):
    assert type(make_ma()) is MaybeAbstract

mut = {"bar"}
MaybeAbstract.__abstractmethods__ = mut
try:
    make_ma()
    assert False, "expected TypeError for mutable abstract set"
except TypeError:
    pass
del MaybeAbstract.__abstractmethods__
assert type(make_ma()) is MaybeAbstract

# Real ABC concrete subclass
class MyABC(abc.ABC):
    @abc.abstractmethod
    def m(self):
        pass


class ConcreteABC(MyABC):
    def __init__(self, a, b):
        self.s = a + b

    def m(self):
        return self.s


def make_abc(a, b):
    return ConcreteABC(a, b)


for _ in range(5):
    assert make_abc(4, 5).m() == 9

# 8. Custom metaclass overriding __call__
class CustomMeta(type):
    def __call__(cls, *args, **kwargs):
        return ("meta", args)


class MetaCls(metaclass=CustomMeta):
    pass


for _ in range(5):
    assert call0(MetaCls) == ("meta", ())

# 9. Polymorphic site mixing Plain, Pair, builtin types, and functions
def poly0(fn):
    return fn()


for _ in range(4):
    assert type(poly0(Plain)) is Plain
    assert poly0(dict) == {}
    assert poly0(list) == []
    assert type(poly0(object)) is object
    assert poly0(lambda: 42) == 42

# 10. Multi-threaded concurrent instantiation + __init__ mutation
class MTClass:
    def __init__(self, a, b):
        self.v = a + b


def mt_make(a, b):
    return MTClass(a, b)


mt_errors = []
barrier = threading.Barrier(3)


def mt_worker():
    try:
        barrier.wait()
        for i in range(400):
            x = mt_make(i, 1)
            assert x.v in (i + 1, i + 2)
    except Exception as exc:
        mt_errors.append(exc)


def mt_mutator():
    try:
        barrier.wait()
        for _ in range(40):
            MTClass.__init__ = lambda self, a, b: setattr(self, "v", a + b + 1)
            MTClass.__init__ = lambda self, a, b: setattr(self, "v", a + b)
    except Exception as exc:
        mt_errors.append(exc)


threads = [
    threading.Thread(target=mt_worker),
    threading.Thread(target=mt_worker),
    threading.Thread(target=mt_mutator),
]
for t in threads:
    t.start()
for t in threads:
    t.join()
assert not mt_errors, f"MT errors: {mt_errors!r}"

print("call_type_spec ok")
