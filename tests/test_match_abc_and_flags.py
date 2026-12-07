"""PEP 634 structural pattern matching: ABC flags, inheritance, registration, MATCH_KEYS."""

import array
import collections
import collections.abc as cabc
import types


def classify(x):
    match x:
        case [*_]:
            return "seq"
        case {}:
            return "map"
        case _:
            return "other"


def classify_map_first(x):
    match x:
        case {}:
            return "map"
        case [*_]:
            return "seq"
        case _:
            return "other"


# Builtins and stdlib containers
for obj in (
    [1, 2],
    (1, 2),
    range(3),
    memoryview(b"abc"),
    array.array("b", b"abc"),
    collections.deque([1, 2]),
    "abc",
    b"abc",
    bytearray(b"abc"),
    {"a": 1},
    types.MappingProxyType({"a": 1}),
    collections.UserDict({"a": 1}),
    collections.UserList([1, 2]),
):
    print(type(obj).__name__, classify(obj), classify_map_first(obj))

# Custom Sequence subclasses with __getitem__ = None or infinite __getitem__
class EmptySeq(cabc.Sequence):
    __getitem__ = None

    def __len__(self):
        return 0


match EmptySeq():
    case []:
        print("EmptySeq matched []")


class UnindexedSeq(cabc.Sequence):
    __getitem__ = None

    def __len__(self):
        return 42


match UnindexedSeq():
    case [*_]:
        print("UnindexedSeq matched [*_]")


class InfSeq(cabc.Sequence):
    def __getitem__(self, i):
        return i

    def __len__(self):
        return 42


match InfSeq():
    case [x, *_, y]:
        print("InfSeq:", x, y)

# UserDict mapping match and **rest
ud = collections.UserDict({0: 1, 2: 3})
match ud:
    case {2: 3, **rest}:
        print("UserDict rest:", rest)

# Custom dict subclass overriding .get()
class OverrideGet(dict):
    @staticmethod
    def get(key, default=None):
        return "override"


match OverrideGet({"k": "orig"}):
    case {"k": v}:
        print("OverrideGet:", v)

# Multiple inheritance MRO precedence
class Mixin:
    pass


class M1(collections.UserDict, cabc.Sequence):
    pass


class M2(dict, cabc.Sequence, Mixin):
    pass


class S1(collections.UserList, cabc.Mapping):
    pass


class S2(collections.UserList, dict, Mixin):
    pass


for cls in (M1, M2, S1, S2):
    print(cls.__name__, classify(cls()), classify_map_first(cls()))

# Late registration propagates to existing and future subclasses
class MapParent:
    pass


class MapChildPre(MapParent):
    pass


class MapGrandPre(MapChildPre):
    pass


cabc.Mapping.register(MapParent)


class MapChildPost(MapParent):
    pass


for cls in (MapParent, MapChildPre, MapGrandPre, MapChildPost):
    print(cls.__name__, classify(cls()), classify_map_first(cls()))


class SeqParent:
    pass


class SeqChildPre(SeqParent):
    pass


cabc.Sequence.register(SeqParent)


class SeqChildPost(SeqParent):
    pass


for cls in (SeqParent, SeqChildPre, SeqChildPost):
    print(cls.__name__, classify(cls()), classify_map_first(cls()))

# str/bytes/bytearray subclasses must ignore Sequence.register
class MyStr(str):
    pass


cabc.Sequence.register(MyStr)
print("MyStr:", classify(MyStr("ab")), bool(MyStr.__flags__ & (1 << 5)))

# __abc_tpflags__ is popped by _abc_init
print("has __abc_tpflags__:", hasattr(cabc.Mapping, "__abc_tpflags__"), hasattr(cabc.Sequence, "__abc_tpflags__"))
for t in (cabc.Sequence, cabc.Mapping, collections.deque, collections.UserDict, bytearray):
    print(t.__name__, bool(t.__flags__ & (1 << 5)), bool(t.__flags__ & (1 << 6)))
