"""What some C functions say of arguments they cannot use."""
import _codecs
import _imp
import _sre
import _thread
import array
import datetime
import os
import pickle
import random
import sqlite3
import warnings

warnings.simplefilter("ignore")


def show(label, f, *args):
    try:
        r = repr(f(*args))
    except Exception as e:
        r = "%s: %s" % (type(e).__name__, e)
    print(label, r)


class B(bytes):
    class Inner(float):
        pass


class L(list):
    pass


class D(datetime.date):
    pass


# A bound builtin goes by the class it was reached through.
for f in (L().append, [].append, B.fromhex, bytes.fromhex, B.Inner.fromhex, D.today, B(b"").hex,
          L.__init_subclass__, L.mro, dict.fromkeys, str.maketrans, len, L().__len__):
    print(f.__name__, f.__qualname__)
show("B.fromhex", B.fromhex)
show("B.fromhex", B.fromhex, "a", "b")
show("bytes.fromhex", bytes.fromhex)
show("Inner.fromhex", B.Inner.fromhex, 1, 2)
show("D.today", D.today, 1)
show("datetime.today", datetime.datetime.today, 1)
show("fromisoformat", D.fromisoformat)


# __get__() of a method checks what it is given as the attribute lookup does.
for label, method in ("set.add", set.add), ("int.__add__", int.__add__):
    for args in (0.5,), (None,), (None, None), (None, str), (), (1, 2, 3), ("a", int):
        show(label, method.__get__, *args)
show("set.add", set.add.__get__({1}), 2)
show("int.__add__", int.__add__.__get__(True), 2)
show("int.__add__", int.__add__, "a", 2)


class Borrowed:
    add = set.add
    __add__ = int.__add__


show("Borrowed", lambda: Borrowed().add)
show("Borrowed", lambda: Borrowed().__add__)
show("Borrowed", lambda: Borrowed() + 1)

show("open", open, os.devnull, "rb", 2**34)
show("enumerate", lambda: list(enumerate("ab", True)))
show("enumerate", enumerate, "ab", 1.5)
show("list.index", [0, 0].index, 0, True)
show("tuple.index", (0, 0).index, 0, True)
print("__index__" in vars(bool), True.__index__())
show("complex", complex, "\u0661_\u0662+\u0663j")
show("complex", complex, "\u0661__\u0662")
for f in _thread.allocate, _thread.allocate_lock:
    show("allocate", f, 1)
    print(f.__name__)
for name in "ascii_iscased", "ascii_tolower", "unicode_iscased", "unicode_tolower":
    f = getattr(_sre, name)
    for args in ("a",), (), (65, 1), (2**31,), (-2**40,), (1.5,):
        show(name, f, *args)
    print([f(c) for c in (64, 65, 90, 91, 97, 122, 123, 0xe9, 0xc9, 0x130, 0xdf, 0x1234, 0x10ffff)])
print(hasattr(_sre, "getlower"))
show("is_builtin", _imp.is_builtin, object)
show("source_hash", _imp.source_hash, "a", b"")
show("source_hash", _imp.source_hash, 1, "a")
show("fix", _imp._fix_co_filename, 1, "a")
show("fix", _imp._fix_co_filename, show.__code__, 1)
show("charmap_build", _codecs.charmap_build, 1)
show("randbytes", random.randbytes, 2**62)
show("getrandbits", random.getrandbits, -1)
show("getrandbits", random.getrandbits, -2**40)
con = sqlite3.connect(":memory:")
show("connection", con)
show("connection", con, 1)
show("connection", con, "a", 2)
print(type(con("select 1")))
con.close()
a = array.array("u", "ab")
show("array", array._array_reconstructor, array.array, "u", 20, b"\xff\xff\xff\xff")

# The argument is looked at before the state it would change.
import _codecs
import _multibytecodec
import _random
import _socket
import _sqlite3
import _thread
import _typing
import locale
import pyexpat
import resource

o = object()
for name, f, args in (
        ("utf_8_encode", _codecs.utf_8_encode, (o,)),
        ("utf_16_le_encode", _codecs.utf_16_le_encode, (o,)),
        ("IncrementalEncoder", _multibytecodec.MultibyteIncrementalEncoder, (o,)),
        ("Random", _random.Random, (1, 2)),
        ("inet_aton", _socket.inet_aton, (o,)),
        ("inet_aton", _socket.inet_aton, (b"127.0.0.1",)),
        ("PrepareProtocol", _sqlite3.PrepareProtocol, (1, 2)),
        ("enable_callback_tracebacks", _sqlite3.enable_callback_tracebacks, (o,)),
        ("_excepthook", _thread._excepthook, (o,)),
        ("TypeVar", _typing.TypeVar, (o,)),
        ("ParamSpec", _typing.ParamSpec, (o,)),
        ("TypeVarTuple", _typing.TypeVarTuple, (o,)),
        ("textdomain", locale.textdomain, ()),
        ("XMLParserType", pyexpat.XMLParserType, ()),
        ("getrusage", resource.getrusage, (o,))):
    try:
        print(name, type(f(*args)).__name__)
    except Exception as e:
        print(name, type(e).__name__, e)

# The decoder's and the encoder's own errors, with all five fields.
import array
import struct
import types

for name, f, args in (
        ("odd length", array._array_reconstructor, (array.array, "u", 18, b"\xff")),
        ("half a pair", array._array_reconstructor, (array.array, "u", 18, b"a\0\0\xd8")),
        ("not code 'u'", array._array_reconstructor, (array.array, "i", 19, b"\0a\0b")),
        ("not ASCII", struct.calcsize, ("\xe9",)),
        ("union", lambda: (int | str).__instancecheck__(1), ())):
    try:
        print(name, f(*args))
    except Exception as e:
        print(name, type(e).__name__, e.args)
print(array._array_reconstructor(array.array, "u", 19, b"\0a\0b"),
      array._array_reconstructor(array.array, "u", 21, b"\0\0\0a\0\1\xf6\0"))

# Which types may be a base, and which may be given an attribute.
import _thread
import collections
import functools

for t in (type(functools.lru_cache(len)), type(iter(collections.deque())),
          type(reversed(collections.deque())), type(iter(collections.OrderedDict())),
          type(collections.namedtuple("x", "a").a), _thread.LockType,
          _thread._ExceptHookArgs, collections.defaultdict, ExceptionGroup,
          types.UnionType, object, type, ValueError):
    try:
        type("X", (t,), {})
        print(t, "is a base")
    except TypeError as e:
        print(e)
    try:
        t.zork = 1
        del t.zork
        print(t, "takes attributes")
    except TypeError as e:
        print(e)
    print(hex(t.__flags__ & ~0x8b0818))     # less the layout and cache bits

# bytes(n) and bytearray(n), where n is an int or has an __index__
class Index:
    def __init__(self, n):
        self.n = n

    def __index__(self):
        return self.n


for make in bytes, bytearray, type("B", (bytes,), {}), type("A", (bytearray,), {}):
    for n in 0, 1, 5, -1, 1 << 63, (1 << 63) - 1, (1 << 63) - 34:
        for arg in n, Index(n):
            try:
                print(make.__name__, make(arg) == b"\0" * n)
            except (ValueError, OverflowError, MemoryError) as e:
                print(make.__name__, type(e).__name__, e)


# None for __class_getitem__ is as good as none.
class Unsubscriptable(list):
    __class_getitem__ = None


try:
    Unsubscriptable[int]
except TypeError as e:
    print(e)
