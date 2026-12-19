"""Asking for more memory than there is raises MemoryError, and goes on."""
import io
import operator
import os
import pickle
import resource
import struct
from array import array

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
