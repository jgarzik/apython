# Paths whose stack alignment was corrected: each runs the code around a
# call that used to be made with rsp 8 off 16, including the releases that
# can deallocate (and so run __del__) from there.
import collections.abc


class Mapping(collections.abc.Mapping):
    def __init__(self, d):
        self._d = d
    def __getitem__(self, k):
        return self._d[k]
    def __iter__(self):
        return iter(self._d)
    def __len__(self):
        return len(self._d)


def kw(**k):
    return sorted(k.items())


# DICT_MERGE over a non-dict mapping: the `keys` lookup and dict() build.
print(kw(**Mapping({"a": 1, "b": 2}), **{"c": 3}))
try:
    kw(**Mapping({"a": 1}), a=2)
except TypeError as e:
    print("TypeError", "multiple values" in str(e))
try:
    kw(**42)
except TypeError as e:
    print("TypeError", str(e))

# SET_UPDATE from a set whose elements die in the release.
class D:
    n = 0
    def __hash__(self):
        return 1
    def __eq__(self, o):
        return self is o
    def __del__(self):
        D.n += 1
s = {*{D() for _ in range(1)}}
print(len(s))
del s
print(D.n)

# BUILD_STRING whose fragments are freed in the release loop.
for i in range(3):
    x = f"{'a' * (i + 20)}-{i * 1000000}-{str(i) * 30}"
print(x)

# LOAD_ATTR of a classmethod, both binding modes, freeing a temporary class.
class C:
    @classmethod
    def m(cls):
        return cls.__name__
print(C.m(), C().m(), getattr(C, "m")())
for i in range(3):
    T = type("T%d" % i, (C,), {})
    print(T.m())
    del T

# LOAD_FROM_DICT_OR_GLOBALS: a class-body name that misses the namespace.
g_val = "global"
class K:
    print(g_val, len)
try:
    exec("class K2:\n    nope_never_defined\n", {})
except NameError as e:
    print("NameError", e)

# CONTAINS_OP by iteration: found, not found, and __eq__ raising.
class It:
    def __init__(self, xs):
        self.xs = xs
    def __iter__(self):
        return iter(self.xs)
print(3 in It([1, 2, 3]), 9 in It([1, 2, 3]), 9 not in It([]))
class Bad:
    def __eq__(self, o):
        raise ValueError("eq")
try:
    Bad() in It([1])
except ValueError as e:
    print("ValueError", e)

# BINARY_OP with a heap-type left operand and an inplace fallback.
class V:
    def __init__(self, v):
        self.v = v
    def __add__(self, o):
        return V(self.v + (o.v if isinstance(o, V) else o))
    def __radd__(self, o):
        return V(o + self.v)
a = V(1)
a += V(2)
a += 3
print(a.v, (4 + V(5)).v)

# super() classmethod binding (LOAD_SUPER_ATTR, attr mode).
class P:
    @classmethod
    def who(cls):
        return "P:" + cls.__name__
class Q(P):
    @classmethod
    def who(cls):
        f = super().who
        return f() + "/Q"
print(Q.who())

# PEP 695 type parameters: CALL_INTRINSIC_2 through typing_call.
exec("""
def f[T: int, *Ts, **P](x: T) -> T:
    return x
class G[U: (int, str)]:
    pass
print(f(5), f.__type_params__[0].__bound__, G.__type_params__[0].__constraints__)
""")

# float.hex's exponent digits, format()'s precision digits, and the marshal
# set arm: rewritten without data-dependent pushes / with the missing pad.
print(" ".join(x.hex() for x in [0.0, 1.0, 0.1, 1e300, 5e-324, 2.5e-310, 1 / 3]))
for spec in [".0f", "#.0f", ".1234f", ".3e", "#.0e", ".17g", ".0%", "+.2e"]:
    print(spec, [format(v, spec)[:30] for v in (1.5, -0.0001, 1e22)])
import marshal
for v in [{1, 2, 3}, frozenset({"a", "b"}), set()]:
    w = marshal.loads(marshal.dumps(v))
    print(type(w).__name__, sorted(map(repr, w)))
s = {1}
r = marshal.loads(marshal.dumps([s, s]))
print(r[0] is r[1], r)
