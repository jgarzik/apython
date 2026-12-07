"""Formatting conformance: printf multi-flags, bytes %c, complex :z, UTF-8 fill."""

from itertools import combinations


# 1. Printf multi-flag combinations (str and bytes)
flags = "-+ #0"
for val, conv in [
    ("1234", "s"),
    ("abc", "r"),
    ("abc", "a"),
    (1234, "d"),
    (-1234, "d"),
    (1234, "o"),
    (-1234, "x"),
    (1234, "X"),
    (1234.567, "f"),
    (-1234.567, "e"),
    (float("inf"), "f"),
    (-float("inf"), "f"),
]:
    for r in range(len(flags) + 1):
        for spec in combinations(flags, r):
            for wp in ("", "10", ".2", "10.2", ".0", "."):
                fmt = "%" + "".join(spec) + wp + conv
                print(fmt, repr(fmt % val))

big = 123456789012345678901234567890
print("big %-032d:", repr("%-032d" % -big))
print("big bytes %-032d:", repr(b"%-032d" % -big))
print("big ba %-032d:", repr(bytearray(b"%-032d") % -big))

# 2. bytes / bytearray %c with bytearray, subclasses, and __index__
class BSub(bytes):
    pass

class BASub(bytearray):
    pass

class Idx:
    def __init__(self, v):
        self.v = v
    def __index__(self):
        return self.v

for obj in (b"Z", bytearray(b"Z"), BSub(b"Z"), BASub(b"Z"), Idx(65)):
    print("b%c:", repr(b"%c" % obj), repr(bytearray(b"%c") % obj))

for bad in (b"ab", bytearray(b"ab"), memoryview(b"Z"), "Z", Idx(-1), Idx(256)):
    try:
        b"%c" % bad
        print("UNEXPECTED", repr(bad))
    except Exception as e:
        print("err", type(bad).__name__, type(e).__name__, str(e))

# 3. Complex negative-zero coercion (PEP 682 `z`)
for z in (-0.j, 0.j, complex(-0.0, -0.0), complex(-0.0, 1.0), complex(0.0, -0.0),
          -.01j, .01j, complex(-0.001, -0.001)):
    for spec in ("z", "z.1f", "+z.1f", " z.1f", "z.1e", "z.1g"):
        print("complex z:", repr(z), spec, repr(format(z, spec)))

# 4. Multi-byte UTF-8 fill characters in format()
print("u2007 <:", repr(format("abc", "\u2007<5")))
print("u2007 >:", repr(format("abc", "\u2007>5")))
print("u2007 ^:", repr(format("abc", "\u2007^6")))
print("2-byte fill:", repr(format("x", "\u00e9^5")))
print("3-byte fill:", repr(format(-42, "\u2605=7d")))
print("4-byte fill:", repr(f"{-0.:\U0001f5a4>z6.1f}"))
print("4-byte center:", repr(f"{'ab':\U0001f5a4^5}"))
print("4-byte eq:", repr(f"{-7:\U0001f5a4=5d}"))
