"""marshal's older formats, and what it says of a stream that is broken."""
import io
import marshal
import random
import struct


def show(data, load=marshal.loads):
    try:
        r = repr(load(data))
    except Exception as e:
        r = "%s: %s" % (type(e).__name__, e)
    print(data[:24], ascii(r)[:160])


# Before version 3 nothing is referred to, so the bytes are the same ones.
VALUES = (1.5, -0.0, 1e300, 0.1, float("inf"), -float("nan"), 1 + 2j, -1.5 - 0j,
          0, -5, 1 << 31, -1 << 31, (-1 << 31) - 1, 1 << 45, 1 << 60, (1 << 60) - 1,
          -1 << 63, 1 << 75, -(1 << 200) + 7, "a", "\u1234", "\ud800x", b"x", (), (1,),
          tuple(range(300)), [1, 2.5], {1: 2}, {3}, frozenset([4]), None, True, ...)
for version in 0, 1, 2:
    for v in VALUES:
        data = marshal.dumps(v, version)
        print(version, data[:40])
        back = marshal.loads(data)
        print(repr(back) == repr(v), type(back) is type(v))
for version in 3, 4:
    for v in (1 << 31, -1 << 40, (1, 2), tuple(range(256))):
        data = marshal.dumps(v, version)
        print(version, data[0] & 0x7f, data[1:6], marshal.loads(data) == v)

# Every code, with everything that can be wrong after it.
n = struct.Struct("<i").pack
TAILS = (b"", b"\0", b"\1", b"\5", n(-1), n(0), n(1), n(1) + b"N", n(3) + b"N", n(3) + b"\x99",
         n(-2**31), n(3) + b"abc", b"\3abc", b"\x031.5", b"\x031.5\x032.5", b"\5 1.5 ", b"\0030x1",
         b"\6nan(1)", b"\3nan", b"\3\xff\xfe1", b"\x05INF\0x", n(2) + b"\1\0\2\0", n(2) + b"\1\0\0\0",
         n(-2) + b"\1\0\2\0", n(5) + b"\1\0" * 5, n(5) + b"\1\0" * 4 + b"\0\0", n(5) + b"\1\0\xff\xff",
         n(1) + b"\xff\xff", n(1) + b"0", n(2) + b"[\0\0\0\0N", b"\2N0", b"\1r" + n(0), n(1) + b"r" + n(0),
         n(4) + b"\xed\xa0\x80x", n(4) + b"\xe2\x82\xacx", n(3) + b"\xe2\x82x", b"N0", b"N", b"0", b"NNNN0",
         b"[\0\0\0\0N0")
for code in b"[(<>su tAaRzZ){lyfxgcI0.NTFSiq?":
    for tail in TAILS:
        if code in b"[(<>" and len(tail) > 3 and tail[2:4] not in (b"\0\0", b"\xff\xff", b"\0\x80"):
            continue        # a count of millions, which CPython makes room for
        show(bytes([code]) + tail)
        if code not in b"()":   # a tuple of itself, half read, crashes CPython
            show(bytes([code | 128]) + tail)
show(b"\xbc" + n(2) + b"Nr" + n(0))             # a set of itself
show(b"\xbe" + n(2) + b"Nr" + n(0))             # a frozenset of itself
show(b"r" + n(-1))

# A tuple in a list in itself.
t = ([],)
t[0].append(t)
r = marshal.loads(marshal.dumps(t))
print(r[0][0] is r)


# Code objects: what each field has to be.
def code(**kw):
    f = dict(argcount=n(0), posonly=n(0), kwonly=n(0), stack=n(1), flags=n(3), code=b"s" + n(2) + b"\x97\0",
             consts=b")\1N", names=b")\0", locals=b")\0", kinds=b"s" + n(0), filename=b"z\1f", name=b"z\1n",
             qualname=b"z\1q", first=n(1), lines=b"s" + n(0), exc=b"s" + n(0))
    f.update(kw)
    return b"c" + b"".join(f.values())


def load_code(data):
    c = marshal.loads(data)
    return c.co_name, c.co_qualname, c.co_filename, c.co_varnames, c.co_argcount, c.co_flags


show(code(), load_code)
names = b")\2z\1az\1b"
kinds = b"s" + n(2) + b"\x20\x20"
show(code(argcount=n(1), locals=names, kinds=kinds), load_code)
for kw in (dict(argcount=n(3), locals=names, kinds=kinds), dict(argcount=n(2), flags=n(7), locals=names, kinds=kinds),
           dict(kwonly=n(1)), dict(code=b"s" + n(1) + b"\x97"), dict(names=b")\1i" + n(1)), dict(locals=b")\1N",
           kinds=b"s" + n(1) + b" ")):
    show(code(**kw), load_code)
for kw in ([{k: n(-1)} for k in ("argcount", "posonly", "kwonly", "stack", "flags")]
           + [{k: b"0"} for k in ("code", "consts", "names", "kinds", "name", "exc")]
           + [{k: b"i" + n(5)} for k in ("code", "consts", "names", "kinds", "filename", "name", "lines")]
           + [dict(posonly=n(1)), dict(locals=names)]):
    try:
        marshal.loads(code(**kw))
    except Exception as e:
        # CPython adds where in its source it looked.
        print(sorted(kw), type(e).__name__, str(e)[-32:])
for i in range(len(code())):
    show(code()[:i])


# From a file.
class Reader:
    def __init__(self, data, more=0):
        self.f = io.BytesIO(data)
        self.more = more

    def read(self, size):
        return self.f.read(size)

    def readinto(self, b):
        return self.f.readinto(b) + self.more


def load(data):
    return marshal.load(Reader(data))


good = marshal.dumps((1, 2.5, "abc", "\u1234", b"x", 1 << 80, [3], {"k": 4 + 5j}), 2)
show(good, load)
for i in range(len(good)):
    show(good[:i], load)
try:
    marshal.load(Reader(good, 1))
except ValueError as e:
    print(e)

# And some noise.
r = random.Random(5)
for _ in range(1500):
    b = bytearray(good)
    for _ in range(r.randint(1, 2)):
        b[r.randrange(len(b))] = r.choice(b"\0\1\2N0ifxlsuazt)[<>{c")
    if any(b[i] and b[i - 4] in b"[(<>sualt" for i in range(4, len(b))):
        continue        # a size that asks for gigabytes
    show(bytes(b))
