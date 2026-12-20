# A NaN is an object like any other: it has an identity of its own, and it
# keeps its sign and its payload.
import array
import cmath
import copy
import json
import marshal
import math
import operator
import pickle
import struct


def bits(x):
    return struct.pack(">d", x).hex()


def make(h):
    return struct.unpack(">d", bytes.fromhex(h))[0]


a, b = float("nan"), float("nan")
print("identity", a is b, a is a, a == a, a != a, id(a) == id(b))
print("list", [a] == [a], [a] == [b], a in [a], a in [b], [a, b].index(b), [a, a].count(a), [a].count(b))
print("tuple", (a,) == (a,), (a,) == (b,), {a: 1} == {a: 1}, {a: 1} == {b: 1})
print("set", len({a, b}), len({a, a}), a in {a}, a in {b}, {a: 1, b: 2}[b], {a: 1}.get(b))
print("hash", hash(a) == hash(a), type(a) is float, isinstance(a, float), repr(a), str(-a), f"{a:.3f}", "%g" % a)
print("order", a < b, a > 1, a <= 1.0, 1 >= a, a < 2**70, bool(a), min(a, 1.0) is a, max(1.0, a))

SIGNED = [float("nan"), float("-nan"), -float("nan"), -float("-nan"), abs(float("-nan")),
          math.copysign(float("nan"), -1.0), math.inf - math.inf, 0.0 * math.inf, math.nan]
print("sign", [math.copysign(1.0, x) for x in SIGNED])
print("bits", [bits(x) for x in SIGNED])

PAYLOADS = ["7ff8000000000001", "fff8000000000123", "7fffffffffffffff", "ffffffffffffffff",
            "fff0000000000001", "7ff0000000000001", "fff1000000000000", "fff8000000000000"]
for h in PAYLOADS:
    x = make(h)
    print(h, bits(x), bits(copy.copy(x)), bits(marshal.loads(marshal.dumps(x))),
          bits(pickle.loads(pickle.dumps(x))), bits(array.array("d", [x])[0]),
          bits(memoryview(array.array("d", [x]))[0]), bits(complex(x, x).imag), bits(+x), bits(-x))
    print("  ", bits(x + 1.0), bits(1.0 * x), bits(x - 2), bits(x / 3), bits(math.fabs(x)), bits(float(x)))


class F(float):
    pass


f = F("-nan")
print("subclass", bits(f), type(+f), bits(+f), f == f, f in [f], float(f) is f)

nums = [a, 1.0, 2, b]
print("sum", math.isnan(sum(nums)), math.isnan(math.fsum([a, 1.0])), math.isnan(a ** 2), a ** 0, 1.0 ** a)
for op in (operator.add, operator.sub, operator.mul, operator.truediv, operator.floordiv, operator.mod, operator.pow):
    print(op.__name__, math.isnan(op(a, 2.5)), math.isnan(op(2.5, a)), math.isnan(op(a, 3)), math.isnan(op(3, a)))
for f in (int, round, math.floor, math.ceil, math.trunc, float.as_integer_ratio):
    try:
        f(a)
    except Exception as e:
        print(f.__name__, type(e).__name__, e)
print(a.is_integer(), a.hex(), a.conjugate() is a, a.real is a, a.imag, round(a, 2), divmod(a, 1.0))
print(math.isnan(a), math.isinf(a), math.isfinite(a), cmath.isnan(a), math.sqrt(a), math.hypot(a, 1.0), math.sin(a))
print(json.dumps([a]), json.loads("NaN"), complex(a, a), a + 1j, "%s %r" % (a, a), format(a, "10"), "{:e}".format(a))
print(sorted([3.0, 1.0]), sorted([a, a]) == [a, a], list(map(math.isnan, [a, 1.0])))


# In loops, so that the specialised instructions see NaNs too.
def loop(v, n):
    t = 0.0
    k = 0
    for i in range(n):
        t = t + v * 1.0 - 0.5
        if t == t:
            k += 1
        if t < 1.0 or t >= 1.0:
            k += 1
        if not t != t:
            k += 1
    return t, k


print("loop", loop(a, 500), loop(1.0, 500), loop(a, 500), loop(-a, 3))


def hold(n):
    xs = [a + i for i in range(n)]
    ys = [a] * 10
    d = {x: i for i, x in enumerate(xs)}
    return len(set(xs)), len(d), all(d[x] == i for i, x in enumerate(xs)), len(set(ys)), xs[3] is xs[4]


print("many", hold(2000))
x = y = a
x += 1.0
print("aug", y is a, x is a, math.isnan(x))
print("const", (lambda: 1e999 - 1e999)() is (lambda: 1e999 - 1e999)(), a.__class__, a.__eq__(a), a.__eq__("x"), a.__hash__() == hash(a))
