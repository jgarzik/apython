import pickle
import types
import typing
import weakref

# GenericAlias descriptors on type, weakref, pickle, iter, subst
ga = list[int]
assert ga.__origin__ is list
assert ga.__args__ == (int,)
assert ga.__parameters__ == ()
assert ga.__unpacked__ is False
for attr in ("__origin__", "__args__", "__parameters__", "__unpacked__", "__getitem__", "__iter__"):
    assert hasattr(types.GenericAlias, attr), attr

# Weakref & pickle on GenericAlias
wr = weakref.ref(ga)
assert wr() is ga
ga2 = pickle.loads(pickle.dumps(ga))
assert ga2 == ga and type(ga2) is types.GenericAlias

# Unpack / iter on GenericAlias
t = typing.TypeVar("T")
tup = tuple[t, ...]
unpacked = next(iter(tup))
assert unpacked.__unpacked__ is True
assert repr(unpacked) == "*tuple[~T, ...]"

# GenericAlias(origin, args) construction and substitution
ga_d = types.GenericAlias(dict, (str, t))
assert ga_d[int] == dict[str, int]

# GenericAlias refuses isinstance/issubclass
for fn, a in ((isinstance, []), (issubclass, list)):
    try:
        fn(a, list[int])
        assert False, "expected TypeError"
    except TypeError:
        pass

# UnionType descriptors, hash/eq matching frozenset, pickle, weakref, isinstance/issubclass
u = int | str
assert u.__args__ == (int, str)
assert hash(u) == hash(frozenset({int, str}))
assert (int | str) == (str | int)
assert hash(int | str) == hash(str | int)
assert hasattr(types.UnionType, "__args__")
assert hasattr(types.UnionType, "__parameters__")
assert isinstance(1, int | str)
assert isinstance("a", int | str)
assert not isinstance(1.5, int | str)
assert issubclass(bool, int | str)
assert not issubclass(float, int | str)
assert pickle.loads(pickle.dumps(u)) == u
try:
    weakref.ref(u)
    assert False, "expected TypeError"
except TypeError:
    pass

# isinstance / issubclass with typing.Union and typing.Optional
assert isinstance(42, typing.Union[int, str])
assert isinstance(None, typing.Optional[int])
assert not isinstance(3.14, typing.Optional[int])
assert issubclass(int, typing.Union[int, str])
assert issubclass(type(None), typing.Optional[str])
assert not issubclass(float, typing.Optional[str])

# PEP 695 generic class with *bases
class Base:
    pass


bases = (Base,)


class Box[T](*bases):
    def __init__(self, x: T):
        self.x = x


assert typing.Generic in Box.__mro__
b = Box[int](7)
assert b.x == 7
assert Box[int].__origin__ is Box

# TypeAliasType generic repr
type Pair[A, B] = tuple[A, B]
assert repr(Pair[int, str]) == "Pair[int, str]"

# TypeVarTuple + Unpack in Generic subclass
Ts = typing.TypeVarTuple("Ts")


class Array(typing.Generic[*Ts]):
    pass


arr_alias = Array[int, str]
assert arr_alias.__origin__ is Array
assert arr_alias.__args__ == (int, str)

print("generics_typing_ok")
