"""object.__reduce_ex__, __reduce__ and __getstate__, and what they refuse."""
import collections
import copy
import copyreg
import io
import re
import sys
import threading
import types


def clean(x):
    return re.sub(r" at 0x[0-9a-f]+", "", repr(x))


def show(label, fn, *args):
    try:
        print(label, "->", clean(fn(*args)))
    except BaseException as e:
        print(label, "!!", type(e).__name__, re.sub(r" at 0x[0-9a-f]+", "", str(e)))


class Plain:
    pass


class Slots:
    __slots__ = ("a", "__private", "c")

    def __init__(self):
        self.a = 1
        self.__private = 2


class Both(Slots):
    pass


class Weak:
    __slots__ = ("x", "__weakref__", "__dict__")


class L(list):
    pass


class D(dict):
    pass


class I(int):
    pass


class T(tuple):
    pass


class S(str):
    pass


def filled(cls, *args, **kw):
    o = cls(*args)
    o.__dict__.update(kw)
    return o


w = Weak()
w.x = 1
w.y = 2
b = Both()
b.d = 4
SAMPLES = [
    object(), Plain(), filled(Plain, a=1, b=[2]), Slots(), b, w,
    filled(L, [1, 2], n=1), L(), filled(D, {"k": 1}, n=1), D(), I(5),
    filled(I, 5, n=1), T((1, 2)), S("s"), 5, 1 << 80, 1.5, "s", b"b", (1, 2),
    [1], {1: 2}, True, None,
]
for i, o in enumerate(SAMPLES):
    for proto in (-1, 0, 1, 2, 4, 5):
        show("%d %d" % (i, proto), o.__reduce_ex__, proto)
    show("%d reduce" % i, o.__reduce__)
    show("%d state" % i, o.__getstate__)
for o in (filled(L, [1, 2], n=1), filled(D, {"k": 1}, n=1)):
    r = o.__reduce_ex__(4)
    print(list(r[3] or ()), list(r[4] or ()))
print(sorted(Slots.__slotnames__), "__slotnames__" in Plain.__dict__,
      "__slotnames__" in Both.__dict__)


# Protocol, and how many of it.
o = Plain()
show("args ()", lambda: o.__reduce_ex__())
show("args 2", lambda: o.__reduce_ex__(1, 2))
for args in (("x",), (1.5,), (1 << 40,), (1 << 70,), (None,)):
    show("args %r" % (args,), o.__reduce_ex__, *args)
    show("args %r" % (args,), o.__reduce_ex__, *args)
show("reduce 1", lambda: o.__reduce__(1))
show("getstate 1", lambda: o.__getstate__(1))


class Index:
    def __index__(self):
        return 2


show("index", o.__reduce_ex__, Index())


# A type's own __reduce__ is the whole answer; an instance's is not asked.
class Reduces:
    def __reduce__(self):
        return object.__reduce__(self)


class Other:
    def __reduce__(self):
        return "other"


show("own reduce", Reduces().__reduce_ex__, 4)
show("other", Other().__reduce_ex__, 2)
x = Other()
x.__reduce__ = lambda: "instance"
show("over instance", x.__reduce_ex__, 2)
p = Plain()
p.__reduce__ = lambda: "instance"
show("instance only", lambda: type(p.__reduce_ex__(2)[0]).__name__)


class Raises:
    @property
    def __reduce__(self):
        raise ZeroDivisionError("reduce")


show("raising reduce", Raises().__reduce_ex__, 2)


# __getnewargs_ex__, __getnewargs__ and what they may answer.
def with_method(name, value, base=object):
    def method(self):
        if isinstance(value, Exception):
            raise value
        return value
    return type("X", (base,), {name: method})()


for value in (((), {}), ((1,), {}), ((1,), {"k": 2}), ((), {"k": 2}), [], (),
              ((1,),), ([], {}), ((), []), None, ValueError("ex")):
    show("ex %r" % (value,), with_method("__getnewargs_ex__", value).__reduce_ex__, 2)
for value in ((), (1, 2), [], None, ValueError("na")):
    show("na %r" % (value,), with_method("__getnewargs__", value).__reduce_ex__, 4)


class NotCallable:
    __getnewargs__ = None


class Static:
    @staticmethod
    def __getnewargs__():
        return ("static",)


class Klass:
    @classmethod
    def __getnewargs_ex__(cls):
        return (cls.__name__,), {}


show("None getnewargs", NotCallable().__reduce_ex__, 2)
show("static getnewargs", Static().__reduce_ex__, 2)
show("class getnewargs", Klass().__reduce_ex__, 2)
p = Plain()
p.__getnewargs__ = lambda: ("unused",)
show("instance getnewargs", lambda: p.__reduce_ex__(2)[1])

# __getstate__: the class's, the instance's, and one that raises.
show("state", with_method("__getstate__", "S").__reduce_ex__, 2)
show("state raises", with_method("__getstate__", KeyError("k")).__reduce_ex__, 2)
p = Plain()
p.__getstate__ = lambda: "mine"
show("instance state", lambda: p.__reduce_ex__(2)[2])


class Super:
    def __getstate__(self):
        return ("super", super().__getstate__())


show("super state", filled(Super, q=1).__reduce_ex__, 2)

# __slotnames__ is the class's to say.
for names in (None, [], ["a"], ["a", "nope"], 5, "a"):
    cls = type("Named", (), {"__slotnames__": names, "a": 7})
    show("slotnames %r" % (names,), cls().__getstate__)


class Grows:
    @property
    def a(self):
        Grows.__slotnames__.append("b")
        return 1


Grows.__slotnames__ = ["a"]
show("growing slotnames", Grows().__getstate__)


class SlotProperty:
    __slots__ = ("a",)

    def __getattr__(self, name):
        raise RuntimeError("no " + name)


show("slot raises", SlotProperty().__reduce_ex__, 2)

# What keeps more than a dict and slots.
REFUSED = [
    property(), staticmethod(len), classmethod(len), (i for i in ()),
    memoryview(b""), types.ModuleType("m"), Plain.__dict__,
    threading.Lock(), threading.RLock(), sys._getframe(), clean.__code__,
    io.FileIO(sys.executable), copyreg.__newobj__.__get__,
    super(Plain, Plain()), type("Prop", (property,), {})(),
    type("Mod", (types.ModuleType,), {})("m"),
]
for i, o in enumerate(REFUSED):
    show("refused %d" % i, object.__reduce_ex__, o, 2)

# The C types that Python classes stand in for here: a copy would share what
# the original holds, and free it twice.
import contextvars, hashlib, mmap, pyexpat, random, select, sqlite3, ssl, zlib
import _random


class Ctx(ssl.SSLContext):
    pass


for make in (select.epoll, select.poll, hashlib.md5, hashlib.sha3_256,
             hashlib.blake2b, contextvars.Context, contextvars.copy_context,
             lambda: contextvars.ContextVar("v"), _random.Random,
             lambda: sqlite3.connect(":memory:"),
             lambda: sqlite3.connect(":memory:").cursor(),
             lambda: Ctx(ssl.PROTOCOL_TLS_CLIENT), ssl.MemoryBIO,
             lambda: mmap.mmap(-1, 10), pyexpat.ParserCreate,
             zlib.compressobj, zlib.decompressobj,
             lambda: open(sys.executable, "rb"), lambda: open("/dev/null"),
             lambda: open(sys.executable, "rb", buffering=0),
             lambda: io.BufferedRWPair(io.BytesIO(), io.BytesIO()),
             lambda: io.IncrementalNewlineDecoder(None, False)):
    o = make()
    show("%s 2" % type(o).__name__, lambda: o.__reduce_ex__(2))
    show("  object's", lambda: object.__reduce_ex__(o, 4))
    if hasattr(o, "close"):
        o.close()

# copy, which is this and the way back.
for o in (filled(Plain, a=1), b, w, filled(L, [1, 2], n=1), filled(D, {"k": 1}, n=1),
          collections.deque([1])):
    for how in (copy.copy, copy.deepcopy):
        c = how(o)
        print(type(c).__name__, c is o, clean(getattr(c, "__dict__", None)),
              clean(c) == clean(o), clean(object.__getstate__(c)))

# copyreg's functions are looked up where they are.
saved = copyreg.__newobj__
try:
    copyreg.__newobj__ = "patched"
    show("patched", lambda: Plain().__reduce_ex__(2)[0])
    del copyreg.__newobj__
    show("gone", lambda: Plain().__reduce_ex__(2)[0])
finally:
    copyreg.__newobj__ = saved

# The state in the order, and with the parts, CPython gives it.
import functools
import xml.etree.ElementTree as ET
print(functools.partial(int).__reduce__(), functools.partial(int, base=2).__reduce__())
print(ET.Element("a", b="c").__getstate__())
