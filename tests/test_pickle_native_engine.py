"""The native _pickle: what it writes, byte for byte, and what it refuses."""
import _pickle
import collections
import copy
import copyreg
import functools
import io
import pickle
import re


def clean(text):
    """The text without what differs from one run, or one build, to the next."""
    text = re.sub(r"0x[0-9a-f]+", "0xX", text)
    return re.sub(r"<module '(\w+)' [^>]*>", r"<module \1>", text)[:300]


def show(label, fn, *args, **kw):
    try:
        print(label, "->", clean(repr(fn(*args, **kw))))
    except BaseException as e:
        print(label, "!!", type(e).__name__, clean(str(e)))


class Plain:
    def __init__(self, **kw):
        self.__dict__.update(kw)

    def __eq__(self, other):
        return type(self) is type(other) and self.__dict__ == other.__dict__

    def method(self):
        return "m"

    class Inner:
        pass


class Slotted:
    __slots__ = ("a", "b")


class WithNewArgsEx:
    def __new__(cls, *args, key=None):
        self = object.__new__(cls)
        self.got = (args, key)
        return self

    def __getnewargs_ex__(self):
        return (1, 2), {"key": "k"}


class WithState:
    def __getstate__(self):
        return ("state", 1)

    def __setstate__(self, state):
        self.restored = state


class MyList(list):
    pass


class MyDict(dict):
    pass


class MyInt(int):
    pass


class Reduced:
    def __init__(self, value):
        self.value = value

    def __reduce__(self):
        return self.value


Point = collections.namedtuple("Point", "x y")
Plain.Inner.__module__ = Plain.__module__

shared = ["shared"]
recursive_list = []
recursive_list.append(recursive_list)
recursive_tuple = ([],)
recursive_tuple[0].append(recursive_tuple)
recursive_dict = {}
recursive_dict["self"] = recursive_dict

SAMPLES = [
    None, True, False, 0, 1, -1, 255, 256, 65535, 65536, -(1 << 31),
    (1 << 31) - 1, 1 << 31, 1 << 63, -(1 << 63), 1 << 300, -(1 << 2100),
    0.0, -0.0, 1.5, 1e300, float("inf"), 3 + 4j,
    "", "a", "é", "\n\\\0\x1a", "\ud800", "\U0001f600", "x" * 255, "x" * 256,
    b"", b"a\n\x00\xff", b"y" * 255, b"y" * 256, bytearray(b"ba"),
    (), (1,), (1, 2), (1, 2, 3), (1, 2, 3, 4), [], [1], [1, 2],
    list(range(1001)), {}, {1: 2}, {i: str(i) for i in range(1001)},
    set(), {1}, frozenset(), frozenset([7]), [shared, shared], (shared, shared),
    Plain(a=1), Plain(), MyList([1, 2]), MyDict(a=1), MyInt(5), Point(1, 2),
    collections.OrderedDict(a=1), collections.deque([1, 2], 5),
    len, int, type(None), type(...), type(NotImplemented), ..., NotImplemented,
    Plain.Inner, Plain.method, "abc".upper, functools.partial(int, "12", base=3),
    range(1, 9, 2), slice(1, 2, 3), collections.Counter("aab"),
    ValueError("v", 1), WithNewArgsEx(1),
]

# Every protocol: the bytes are the test, then the way back.
for i, obj in enumerate(SAMPLES):
    for proto in range(6):
        try:
            data = _pickle.dumps(obj, proto)
        except Exception as e:
            print(i, proto, type(e).__name__, e)
            continue
        # 3.12.4 stopped memoizing what a nested name is looked up in.
        if b"getattr" not in data:
            print(i, proto, len(data), data[:120])
        back = _pickle.loads(data)
        assert repr(back) == repr(obj) or type(back) is type(obj), (obj, back)

for obj in (recursive_list, recursive_tuple, recursive_dict):
    for proto in range(6):
        data = _pickle.dumps(obj, proto)
        print(proto, data)
        back = _pickle.loads(data)
        print(back[0] is back if type(back) is list else type(back).__name__)

# Frames: the boundary, and an object too big for one.
for n in (65000, 65530, 65536, 70000, 140000):
    data = _pickle.dumps([b"a" * n, "tail", "b" * n, 1], 4)
    print(n, len(data), data[:24], data.count(b"\x95"))
    assert _pickle.loads(data) == [b"a" * n, "tail", "b" * n, 1]
    writes = []

    class W:
        def write(self, b):
            writes.append(len(b))

    _pickle.Pickler(W(), 4).dump([b"a" * n, "tail"])
    print(writes)
data = _pickle.dumps(["k%d" % i for i in range(20000)], 5)
print(len(data), data.count(b"\x95"))
assert _pickle.loads(data) == ["k%d" % i for i in range(20000)]

# Fast mode, and what it cannot do.
out = io.BytesIO()
p = _pickle.Pickler(out, 2)
print(p.bin, p.fast)
p.fast = 1
p.dump([shared, shared])
print(out.getvalue())
show("fast cycle", p.dump, recursive_list)

# The memo is the caller's to read, copy, clear and replace.
out = io.BytesIO()
p = _pickle.Pickler(out, 4)
p.dump("one")
p.dump("two")
p.dump(shared)
memo = p.memo.copy()
print(sorted((i, v) for i, v in memo.values()))
mark = out.tell()
p.dump(shared)
print(out.getvalue()[mark:])
p.clear_memo()
print(p.memo.copy())
p.memo = memo
mark = out.tell()
p.dump(shared)
print(out.getvalue()[mark:])
u = _pickle.Unpickler(io.BytesIO(out.getvalue()))
print([u.load() for _ in range(4)], u.memo.copy())
u.memo = u.memo
u.memo.clear()
print(u.memo.copy(), type(u.memo).__name__, type(p.memo).__name__)
show("proxy hash", hash, p.memo)
show("copy", copy.copy, p)


# Persistent ids, by subclass and by attribute, at both kinds of protocol.
class PidPickler(_pickle.Pickler):
    def persistent_id(self, obj):
        if isinstance(obj, Plain):
            return "pid-%s" % obj.n
        return None


class PidUnpickler(_pickle.Unpickler):
    def persistent_load(self, pid):
        return ("loaded", pid)


for proto in (0, 1, 5):
    out = io.BytesIO()
    PidPickler(out, proto).dump([Plain(n=1), 2, Plain(n=3)])
    print(out.getvalue())
    print(PidUnpickler(io.BytesIO(out.getvalue())).load())
    show("no persistent_load", _pickle.loads, out.getvalue())
out = io.BytesIO()
p = _pickle.Pickler(out, 1)
show("unset", getattr, p, "persistent_id")
p.persistent_id = lambda o: "é" if o == 5 else None
p.dump([5])
print(out.getvalue(), p.persistent_id(5))
p0 = _pickle.Pickler(io.BytesIO(), 0)
p0.persistent_id = lambda o: "é"
show("non-ascii pid", p0.dump, 1)


# reducer_override and the dispatch tables.
class Override(_pickle.Pickler):
    def reducer_override(self, obj):
        if isinstance(obj, type) and obj is Plain:
            return str, ("the class",)
        if obj is len:
            return "len"
        if obj is abs:
            return 5
        return NotImplemented


def by_override(obj):
    out = io.BytesIO()
    Override(out, 4).dump(obj)
    return _pickle.loads(out.getvalue())


show("override", by_override, [Plain, len, int])
show("override bad", by_override, abs)


class Table(_pickle.Pickler):
    dispatch_table = {Plain: lambda o: (str, ("from class table",))}


out = io.BytesIO()
Table(out).dump(Plain())
print(_pickle.loads(out.getvalue()))
out = io.BytesIO()
p = _pickle.Pickler(out)
p.dispatch_table = collections.ChainMap({Plain: lambda o: (str, ("own",))},
                                        copyreg.dispatch_table)
p.dump([Plain(), 3j])
print(_pickle.loads(out.getvalue()))

# What a reduction may not be.
for bad in ((), (1,), (1, 2), (int, 2), ("x", ()), (int, (), None, 5),
            (int, (), None, None, 5), (int, (), None, None, None, 5),
            (1, 2, 3, 4, 5, 6, 7), 5, None, "no.such", "nosuch",
            (copyreg.__newobj__, ()), (copyreg.__newobj__, (5,)),
            (copyreg.__newobj__, (int,)),
            (copyreg.__newobj_ex__, (int, ())),
            (copyreg.__newobj_ex__, (int, 5, {})),
            (copyreg.__newobj_ex__, (int, (), 5))):
    for proto in (1, 2, 4):
        show("reduce %r %d" % (type(bad).__name__, proto), _pickle.dumps,
             Reduced(bad), proto)
show("state setter", lambda: _pickle.loads(_pickle.dumps(
    Reduced((Plain, (), {"a": 1}, None, None, setattr_state)))).__dict__)


def setattr_state(obj, state):
    obj.via = sorted(state)


show("state setter", lambda: _pickle.loads(_pickle.dumps(
    Reduced((Plain, (), {"a": 1}, None, None, setattr_state)))).__dict__)
show("WithState", lambda: _pickle.loads(_pickle.dumps(WithState())).restored)
show("slots p1", _pickle.dumps, Slotted(), 1)
s = Slotted()
s.a = 4
show("slots", lambda: _pickle.loads(_pickle.dumps(s, 2)).a)
show("local class", _pickle.dumps, type("Local", (), {}))
show("lambda", _pickle.dumps, lambda: 0)
show("generator", _pickle.dumps, (i for i in ()))
show("nested p1", lambda: _pickle.loads(_pickle.dumps(Plain.Inner, 1)))

# Out-of-band buffers.
raw = bytearray(b"payload")
bufs = []
data = _pickle.dumps([_pickle.PickleBuffer(raw), _pickle.PickleBuffer(b"ro")],
                     5, buffer_callback=bufs.append)
print(data, [bytes(b) for b in bufs])
back = _pickle.loads(data, buffers=bufs)
print([type(b).__name__ for b in back])
show("no buffers", _pickle.loads, data)
show("few buffers", _pickle.loads, data, buffers=[b"x"])
show("in band", lambda: _pickle.loads(_pickle.dumps(_pickle.PickleBuffer(raw), 5)))
show("callback p4", _pickle.dumps, 1, 4, buffer_callback=print)
show("callback true", lambda: _pickle.loads(_pickle.dumps(
    _pickle.PickleBuffer(raw), 5, buffer_callback=lambda b: True)))

# Extension codes.
copyreg.add_extension(__name__, "Plain", 0x12)
copyreg.add_extension(__name__, "Slotted", 0x1234)
copyreg.add_extension(__name__, "MyInt", 0x12345678)
for c in (Plain, Slotted, MyInt):
    data = _pickle.dumps(c, 2)
    print(data, _pickle.loads(data) is c)
for c, code in (("Plain", 0x12), ("Slotted", 0x1234), ("MyInt", 0x12345678)):
    copyreg.remove_extension(__name__, c, code)
copyreg.clear_extension_cache()
show("unregistered", _pickle.loads, b"\x80\x02\x82\x12.")
show("ext zero", _pickle.loads, b"\x80\x02\x82\x00.")

# Names across the 2/3 divide.
for name in ("xrange", "unicode", "reduce"):
    show(name, _pickle.loads, b"c__builtin__\n%s\n." % name.encode())
    show(name, _pickle.loads, b"c__builtin__\n%s\n." % name.encode(),
         fix_imports=False)
show("range p2", _pickle.dumps, range, 2)
show("range p2 raw", _pickle.dumps, range, 2, fix_imports=False)

# Python 2's strings.
for enc in ("ASCII", "latin-1", "bytes", "utf-8"):
    for text in (b"S'a\\xe9'\n.", b"U\x02a\xe9.", b"T\x01\x00\x00\x00a."):
        show(enc, _pickle.loads, text, encoding=enc)
show("errors", _pickle.loads, b"U\x02a\xe9.", errors="replace")

# Streams no pickler wrote.
MALFORMED = [
    b"", b".", b"N", b"0.", b"1.", b"2.", b"(.", b"(0", b"t.", b"l.", b"d.",
    b"(K\x01d.", b"(K\x01K\x02d.", b"]a.", b"K\x01K\x02a.", b"]e.", b"](e.",
    b"}s.", b"}K\x01s.", b"}(K\x01u.", b"K\x05(K\x01K\x02u.", b"\x8f(\x90.",
    b"K\x05(K\x01\x90.", b"g1\n.", b"gx\n.", b"h\x05.", b"j\x01\x00\x00\x00.",
    b"p1\n.", b"Np-1\n.", b"Npx\n.", b"\x94.", b"I\n.", b"Ix\n.", b"I01\n.",
    b"I00\n.", b"I12", b"L\n.", b"L5L\n.", b"F\n.", b"Fx\n.",
    b"F1e999\n.", b"G\x00.", b"J\x01.", b"M\x01.", b"K", b"\x8a\x00.",
    b"\x8a\x05ab.", b"\x8b\xff\xff\xff\xff.", b"\x8b\x01\x00\x00\x00\x05.",
    b"S\n.", b"S'\n.", b"S'a\n.", b"Sa\n.", b"S'\\x'\n.", b"V\\u12\n.",
    b"V\\u00e9\n.", b"T\xff\xff\xff\xff.", b"X\x05\x00\x00\x00ab.",
    b"X\x01\x00\x00\x00\xff.", b"\x8c\x01", b"\x8d" + b"\xff" * 8 + b".",
    b"\x8e" + b"\xff" * 8 + b".", b"\x96" + b"\xff" * 8 + b".",
    b"B\x05\x00\x00\x00a.", b"C\x02a.", b"\x80", b"\x80\x06.", b"\x80\xff.",
    b"\x95\x01.", b"\x95\x05\x00\x00\x00\x00\x00\x00\x00N.",
    b"\x95\x01\x00\x00\x00\x00\x00\x00\x00N.",
    b"\x95\x02\x00\x00\x00\x00\x00\x00\x00K\x01.",
    b"\x95\x01\x00\x00\x00\x00\x00\x00\x00K\x01.",
    b"\x95" + b"\xff" * 8 + b".", b"\xff.", b"Z.", b"\x00", b"\x7f.",
    b"c\n.", b"cos\n.", b"cos", b"cnosuchmod\nx\n.", b"cos\nnosuch\n.",
    b"c\xe9\nx\n.", b"\x93.", b"NN\x93.", b"\x8c\x02os\x8c\x05a.b.c\x93.",
    b"\x80\x04\x8c\x02os\x8c\x05a.b.c\x93.",
    b"R.", b"NR.", b"NNR.", b"cbuiltins\nint\nNR.", b"cbuiltins\nint\n)R.",
    b"\x81.", b"NN\x81.", b"cbuiltins\nint\nN\x81.", b"N)\x81.",
    b"cbuiltins\nint\n)\x81.", b"cbuiltins\nint\n)N\x92.",
    b"cbuiltins\nint\n)}\x92.", b"N)}\x92.", b"b.", b"Nb.", b"NNb.",
    b"N}b.", b"N}K\x01K\x02sb.", b"N(NNtb.", b"(ibuiltins\nint\n.",
    b"(ibuiltins", b"ibuiltins\nint\n.", b"(o.", b"(cbuiltins\nint\no.",
    b"(No.", b"o.", b"P1\n.", b"Q.", b"NQ.", b"P\xe9\n.", b"\x97.", b"\x98.",
    b"N\x98.", b"\x85.", b"\x86.", b"N\x86.", b"\x87.", b"NN\x87.",
    b"(\x91.", b"\x91.", b"(]\x91.", b"}]Ns.", b"NNN.", b"(N.", b"r\x01.",
    b"Nr\x00\x00\x00\x00j\x00\x00\x00\x00.",
]
for data in MALFORMED:
    show(repr(data), _pickle.loads, data)
    show("  file", _pickle.load, io.BytesIO(data))


# Files that answer badly.
class File:
    def __init__(self, read=None, readline=None):
        self.r, self.rl = read, readline

    def read(self, n):
        return self.r

    def readline(self):
        return self.rl


show("str read", _pickle.load, File("x", "y"))
show("none read", _pickle.load, File(None, None))
show("long read", _pickle.load, File(b"N.", b""))
show("no read", _pickle.load, object())
show("no write", _pickle.dump, 1, object())
show("no readline", _pickle.load, type("F", (), {"read": lambda s, n: b""})())


class ReadInto(File):
    def __init__(self, data):
        self.f = io.BytesIO(data)
        self.sizes = []

    def read(self, n):
        self.sizes.append(("read", n))
        return self.f.read(n)

    def readline(self):
        self.sizes.append("line")
        return self.f.readline()

    def readinto(self, b):
        self.sizes.append(("into", len(b)))
        return self.f.readinto(b)


for obj, proto in (([1, "two", 3.0], 0), ([1, "two"], 2), (["f", b"z" * 70000], 4),
                   (bytearray(b"q" * 70000), 5)):
    f = ReadInto(_pickle.dumps(obj, proto))
    print(_pickle.load(f) == obj, f.sizes[:12])

# One object after another, with the position left exact.
f = io.BytesIO()
for i in range(5):
    _pickle.dump(("item", i), f, i % 6)
f.write(b"trailing")
f.seek(0)
print([_pickle.load(f) for _ in range(5)], f.read())


# find_class, and an Unpickler used again.
class Restricted(_pickle.Unpickler):
    def find_class(self, module, name):
        if module == "builtins" and name == "range":
            return super().find_class(module, name)
        raise pickle.UnpicklingError("forbidden %s.%s" % (module, name))


show("allowed", Restricted(io.BytesIO(_pickle.dumps(range(3)))).load)
show("forbidden", Restricted(io.BytesIO(_pickle.dumps(len))).load)
u = _pickle.Unpickler(io.BytesIO())
show("find_class", u.find_class, "builtins", "int")
show("find_class none", u.find_class, "math", None)
show("find_class dotted", u.find_class, "os", "path.join")


# User code that changes what is being pickled.
class Popper:
    def __reduce__(self):
        del GROWING[2:]
        return int, ()


GROWING = [1, Popper(), 3, 4, 5]
show("shrinking list", lambda: _pickle.loads(_pickle.dumps(GROWING)))


class Mutates:
    def __reduce__(self):
        CHANGING[len(CHANGING)] = 1
        return int, ()


CHANGING = {0: Mutates()}
show("changing dict", _pickle.dumps, CHANGING)

deep = []
for _ in range(100000):
    deep = [deep]
show("deep", _pickle.dumps, deep)
