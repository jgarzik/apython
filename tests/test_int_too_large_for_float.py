"""An int no double can hold is an OverflowError wherever a float is wanted, not an infinity."""
import array
import cmath
import datetime
import math
import random
import struct
import time


def t(n, f, *a):
    try:
        print(n, repr(f(*a))[:150])
    except Exception as e:
        print(n, type(e).__name__, str(e)[:200])


class F(float):
    pass


class I:
    def __index__(s):
        return 2**2000


B = 2**2000
t(1, array.array, "d", [B])
t(2, array.array, "f", [B])
t(3, float, B)
t(4, math.sqrt, B)
t(5, math.sin, B)
t(6, math.hypot, B)
t(7, float.fromhex, "0x1p5000")
t(8, array.array, "d", [I()])
t(9, "%f".__mod__, B)
t(10, format, B, "f")
t(11, complex, B)
t(12, lambda: B * 1.0)
t(13, lambda: B / 2.0)
t(14, lambda: 1.0 + B)
t(15, lambda: 1.0 < B)
t(16, math.ldexp, B, 1)
t(17, math.pow, B, 1)
t(18, math.fsum, [B])
t(19, float.__new__, F, B)
t(20, math.fmod, B, 3)
t(21, math.isnan, B)
t(22, math.dist, [B], [0])
t(23, math.copysign, B, 1)
t(24, math.atan2, B, 1)
t(25, array.array("d",[1]).__setitem__, 0, B)
t(26, complex, 1, B)
t(27, lambda: 1j * B)
t(28, lambda: B ** 0.5)
t(29, lambda: divmod(B, 1.5))
t(30, math.frexp, B)
t(31, math.modf, B)
t(32, math.degrees, B)
t(33, math.nextafter, B, 1)
t(34, lambda: math.prod([1.5, B]))
t(35, lambda: sum([1.5, B]))
t(36, struct.pack, "d", I())
t(37, lambda: B % 1.5)
t(38, lambda: B // 1.5)
t(39, pow, 1.5, B)
t(40, math.sumprod, [1.5], [B])
t(41, math.isclose, B, 1)
t(42, time.sleep, B)
t(43, time.localtime, B)
t(44, cmath.sqrt, B)
t(45, lambda: 1j + B)
t(46, lambda: (1.5).__eq__(B))
t(47, round, 1.5, B)
t(48, random.Random(1).expovariate, B)
t(49, datetime.timedelta, B)
t(50, lambda: datetime.timedelta(1) * B)
t(51, struct.pack, "e", 70000)
t(52, struct.pack, "<f", 2**200)
t(53, struct.pack, "<f", True)
t(54, struct.pack, "f", 2**200)


class N:
    def __init__(s, v):
        s.v = v

    def __index__(s):
        return s.v


class V:
    def __init__(s, v):
        s.v = v

    def __float__(s):
        return s.v


for f in (math.sqrt, math.sin, math.floor, math.gamma, math.isfinite, float, complex):
    for v in (N(2**2000), N(-2**2000), V(2**2000), V("a"), V(float("inf")), N(3)):
        t(f.__name__, f, v)
for spec in ("f", "e", "g", "%", ".3", "n", "010.2f"):
    t(spec, format, B, spec)
