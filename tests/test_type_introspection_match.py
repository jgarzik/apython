import abc
import inspect
import types


# 1. type.__flags__: IS_ABSTRACT, METHOD_DESCRIPTOR, DISALLOW_INSTANTIATION,
#    MATCH_SELF, SEQUENCE, MAPPING
TPFLAGS_SEQUENCE = 1 << 5
TPFLAGS_MAPPING = 1 << 6
TPFLAGS_DISALLOW_INSTANTIATION = 1 << 7
TPFLAGS_METHOD_DESCRIPTOR = 1 << 17
TPFLAGS_IS_ABSTRACT = 1 << 20
TPFLAGS_MATCH_SELF = 1 << 22


class AbsBase(abc.ABC):
    @abc.abstractmethod
    def f(self):
        pass


class ConcreteSub(AbsBase):
    def f(self):
        return 1


class StillAbs(AbsBase):
    pass


assert inspect.isabstract(AbsBase)
assert bool(AbsBase.__flags__ & TPFLAGS_IS_ABSTRACT)
assert not inspect.isabstract(ConcreteSub)
assert not bool(ConcreteSub.__flags__ & TPFLAGS_IS_ABSTRACT)
assert inspect.isabstract(StillAbs)
assert bool(StillAbs.__flags__ & TPFLAGS_IS_ABSTRACT)

for t in (list, tuple, range, memoryview):
    assert bool(t.__flags__ & TPFLAGS_SEQUENCE), t
for t in (dict, types.MappingProxyType):
    assert bool(t.__flags__ & TPFLAGS_MAPPING), t
for t in (int, str, object):
    assert not (t.__flags__ & (TPFLAGS_SEQUENCE | TPFLAGS_MAPPING)), t

for t in (types.FunctionType, types.MethodDescriptorType, types.WrapperDescriptorType):
    assert bool(t.__flags__ & TPFLAGS_METHOD_DESCRIPTOR), t
for t in (types.BuiltinFunctionType, types.MethodType, object):
    assert not bool(t.__flags__ & TPFLAGS_METHOD_DESCRIPTOR), t

for t in (types.MethodDescriptorType, types.WrapperDescriptorType,
          types.BuiltinFunctionType, types.GetSetDescriptorType):
    assert bool(t.__flags__ & TPFLAGS_DISALLOW_INSTANTIATION), t
for t in (object, int, str, list, dict):
    assert not bool(t.__flags__ & TPFLAGS_DISALLOW_INSTANTIATION), t

for t in (bool, bytearray, bytes, dict, float, frozenset, int, list, set, str, tuple):
    assert bool(t.__flags__ & TPFLAGS_MATCH_SELF), t
assert not bool(object.__flags__ & TPFLAGS_MATCH_SELF)


# 2. type.__itemsize__
class MyTuple(tuple):
    pass


class MyBytes(bytes):
    pass


class MyInt(int):
    pass


class MyMeta(type):
    pass


assert tuple.__itemsize__ > 0
assert MyTuple.__itemsize__ == tuple.__itemsize__
assert memoryview.__itemsize__ > 0
assert bytes.__itemsize__ == 1
assert MyBytes.__itemsize__ == 1
assert int.__itemsize__ > 0
assert bool.__itemsize__ == int.__itemsize__
assert MyInt.__itemsize__ == int.__itemsize__
assert type.__itemsize__ > 0
assert MyMeta.__itemsize__ == type.__itemsize__
assert object.__itemsize__ == 0
assert str.__itemsize__ == 0
assert list.__itemsize__ == 0
assert dict.__itemsize__ == 0


# 3. type.__weakrefoffset__
class Plain:
    pass


class SlottedNoWR:
    __slots__ = ('a',)


class SlottedWR:
    __slots__ = ('a', '__weakref__')


assert Plain.__weakrefoffset__ != 0
assert SlottedNoWR.__weakrefoffset__ == 0
assert SlottedWR.__weakrefoffset__ != 0
assert int.__weakrefoffset__ == 0
assert str.__weakrefoffset__ == 0
assert tuple.__weakrefoffset__ == 0


# 4. MATCH_CLASS self-matching
class PlainSubStr(str):
    pass


class CustomSubStr(str):
    __match_args__ = ('a', 'b')
    a = 10
    b = 20


for cls, val in [
    (str, "hello"),
    (int, 42),
    (bool, True),
    (float, 3.5),
    (bytes, b"ab"),
    (bytearray, bytearray(b"cd")),
    (list, [1, 2]),
    (tuple, (3, 4)),
    (dict, {"k": 1}),
    (set, {1, 2}),
    (frozenset, frozenset({3})),
    (PlainSubStr, PlainSubStr("sub")),
]:
    match val:
        case cls(captured):
            assert captured == val and type(captured) is type(val)
        case _:
            raise AssertionError(f"failed to match {cls}({val!r})")

match CustomSubStr("x"):
    case CustomSubStr(a, b):
        assert (a, b) == (10, 20)
    case _:
        raise AssertionError("CustomSubStr failed")

try:
    match "abc":
        case str(x, y):
            pass
except TypeError as e:
    print("match_self_err:", e)


# 5. func.__qualname__ in arity errors and method repr
def sample(a, b=1, *, c):
    return a, b, c


sample.__qualname__ = "Renamed.sample"
for call in [
    lambda: sample(),
    lambda: sample(1),
    lambda: sample(1, 2, 3),
    lambda: sample(1, c=2, bad=3),
    lambda: sample(1, a=2, c=3),
]:
    try:
        call()
    except TypeError as e:
        print("qualname_err:", e)


class Box:
    pass


Box.m = sample
assert "Renamed.sample" in repr(Box().m), repr(Box().m)


# 6. type.__new__ arity errors
class M(type):
    pass


for fn in [
    lambda: M(),
    lambda: M(5),
    lambda: M(1, 2),
    lambda: M(1, 2, 3, 4),
    lambda: type.__new__(type, 1),
]:
    try:
        fn()
    except TypeError as e:
        print("type_new_err:", e)

print("ok")
