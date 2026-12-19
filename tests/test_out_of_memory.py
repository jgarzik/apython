"""Asking for more memory than there is raises MemoryError, and goes on."""
import io
import operator
import os
import pickle
import resource
import struct
from array import array
from collections import deque

# Small enough that nothing here takes long, large enough to load modules.
LIMIT = 1700 << 20      # includes 1 GiB that one of the interpreters only reserves
resource.setrlimit(resource.RLIMIT_AS, (LIMIT, LIMIT))
M = 1 << 20


def check(name, f, *args):
    try:
        r = f(*args)
    except Exception as e:
        print(name, type(e).__name__, str(e))
    else:
        print(name, "gave", type(r).__name__, len(r) if hasattr(r, "__len__") else "")


# One request, at sizes that are merely too big and ones that no machine has.
for bits in 32, 34, 45, 61:
    n = 1 << bits
    print("bits", bits)
    check("bytes", bytes, n)
    check("bytearray", bytearray, n)
    for seq in b"ab", bytearray(b"ab"), "ab", "\u1234b", [0], (0,), array("q", [0]):
        check("repeat " + type(seq).__name__, operator.mul, seq, n)
    for seq in bytearray(b"ab"), [0], array("q", [0]):
        check("in-place repeat " + type(seq).__name__, operator.imul, seq, n)
        check("unharmed", list, seq)
    for s in "a", b"a":
        for m in "ljust", "rjust", "center", "zfill":
            check(type(s).__name__ + "." + m, getattr(s, m), n)
    check("format int", format, 1, str(n))
    check("format str", format, "a", str(n))
    check("format float", format, 1.0, str(n))
    check("percent", lambda: "%*d" % (n, 1))
    check("percent bytes", lambda: b"%*d" % (n, 1))
    check("to_bytes", (1).to_bytes, n, "big")
    check("struct", struct.pack, "%dx" % n)
    check("list(range)", list, range(n))
    check("tuple(range)", tuple, range(n))
    check("extend(range)", [].extend, range(n))
    check("urandom", os.urandom, n)
    with open("/dev/null", "rb", 0) as f:
        check("os.read", os.read, f.fileno(), n)
        check("pread", os.pread, f.fileno(), n, 0)
        check("FileIO.read", f.read, n)
    check("pickle bytes", pickle.load, io.BytesIO(b"\x80\x04\x8e" + struct.pack("<Q", n) + b"abc."))
    check("pickle bytearray", pickle.load, io.BytesIO(b"\x80\x05\x96" + struct.pack("<Q", n) + b"abc."))


class Hint:
    def __init__(self, n):
        self.n = n

    def __iter__(self):
        return iter(())

    def __length_hint__(self):
        return self.n


def into(base):
    def extend(h):
        base.extend(h)
        return base
    return extend


def into_slice(h):
    x = [1, 2, 3]
    x[0:1] = h
    return x


def into_steps(h):
    x = [1, 2, 3]
    x[::2] = h
    return x


def in_place(h):
    x = [1]
    x += h
    return x


# A length only claimed: too long for the memory, and too long to add.
for hint in 1 << 45, 1 << 60, (1 << 63) - 5, (1 << 63) - 1:
    h = Hint(hint)
    print("hint", hint)
    for f in (list, tuple, bytes, bytearray, sorted, into([]), into([1] * 4), into(bytearray(b"abcd")),
              lambda h: [*h], lambda h: [0, *h], into_slice, into_steps, in_place):
        check("  hint", f, h)


# Growth, until there is no more.
def grow(name, f, *args):
    try:
        f(*args)
    except MemoryError:
        print("grow", name, "MemoryError")


def double(x):
    while True:
        x = x + x


def extend(x, more):
    while True:
        x += more


def fill(add):
    i = 0
    while True:
        add(i)
        i += 1


grow("str", double, "ab" * 1000)
grow("bytes", double, b"ab" * 1000)
grow("list", double, [0] * 1000)
grow("tuple", double, (0,) * 1000)
grow("str in place", extend, "ab", "ab" * M)
grow("list in place", extend, [], [0] * M)
grow("bytearray extend", fill, lambda i, b=bytearray(): b.extend(b"ab" * M))
grow("append", fill, [].append)
grow("deque", fill, deque([0] * (16 * M)).append)
grow("set", fill, set().add)
grow("set(range)", set, range(1 << 40))
grow("dict", dict.fromkeys, range(1 << 40))
grow("setdefault", fill, {}.setdefault)
grow("join", "ab".join, ["c" * M] * 2000)
grow("bytes join", b"ab".join, [b"c" * M] * 2000)
grow("replace", ("a" * M).replace, "a", "b" * 2000)
grow("replace empty", ("a" * M).replace, "", "b" * 2000)
grow("bytes replace", (b"a" * M).replace, b"a", b"b" * 2000)
grow("split", ("a " * (250 * M)).split)
grow("split at", ("a," * (250 * M)).split, ",")
grow("rsplit", ("a " * (250 * M)).rsplit)
grow("splitlines", ("a\n" * (250 * M)).splitlines)
grow("memoryview.tolist", memoryview(b"a" * (200 * M)).tolist)
grow("array.tolist", array("b", b"a" * (200 * M)).tolist)
grow("list repr", repr, ["a" * M] * 2000)
grow("tuple repr", repr, ("a" * M,) * 2000)
grow("dict repr", repr, dict.fromkeys(range(2000), "a" * M))
grow("bytes repr", repr, b"\0" * (500 * M))
grow("BytesIO", lambda: fill(lambda i, b=io.BytesIO(): b.write(b"a" * M)))
grow("StringIO", lambda: fill(lambda i, b=io.StringIO(): b.write("a" * M)))
with open("/dev/zero", "rb") as f:
    grow("read all", f.read)
with open("/dev/zero") as f:
    grow("read text", f.read)
s = set(range(4 * M))
grow("set copies", lambda: [s.copy() for _ in range(100)])
grow("set unions", lambda: [s | {-1} for _ in range(100)])
del s
print(sum([1, 2, 3]), "still here")
