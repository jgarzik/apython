import builtins
import cmath
import gc
import math
import operator
import sys
import time
import unicodedata

# 1. Explicit regression cases from design review finding 5
BOGUS_CALLS = [
    (len, {"x": [1, 2]}),
    (abs, {"x": -3}),
    (ord, {"c": "a"}),
    (chr, {"i": 65}),
    (hash, {"obj": 1}),
    (id, {"obj": 1}),
    (callable, {"obj": 1}),
    (repr, {"obj": 1}),
    (hex, {"number": 10}),
    (oct, {"number": 10}),
    (bin, {"number": 10}),
    (ascii, {"obj": "a"}),
    (isinstance, {"cls": int}),
    (issubclass, {"cls": int}),
    (divmod, {"y": 2}),
    (math.sqrt, {"x": 4}),
    (math.floor, {"x": 4.5}),
    (math.ceil, {"x": 4.5}),
    (math.sin, {"x": 0.0}),
    (cmath.sqrt, {"z": 4}),
    (operator.add, {"b": 2}),
    (iter, {"o": [1]}),
    (next, {"i": iter([1])}),
    (range, {"stop": 3}),
    (slice, {"stop": 3}),
    (sys.getrefcount, {"o": 1}),
    (sys.getrecursionlimit, {"x": 1}),
    (time.time, {"x": 1}),
    (unicodedata.name, {"chr": "A"}),
    (gc.isenabled, {"x": 1}),
]

for fn, kw in BOGUS_CALLS:
    try:
        if fn in (isinstance, divmod, operator.add):
            fn(1, **kw)
        elif fn is issubclass:
            fn(int, **kw)
        else:
            fn(**kw)
        raise AssertionError(f"{fn!r} unexpectedly accepted kwargs {kw!r}")
    except TypeError:
        pass

# 2. Valid keyword-accepting builtins must continue to work
assert round(3.14159, ndigits=2) == 3.14
assert sorted([3, 1, 2], reverse=True) == [3, 2, 1]
assert min([1, 2], default=0) == 1
assert max([], default=42) == 42
assert sum([1, 2], start=10) == 13
assert pow(2, 3, mod=5) == 3
assert int("10", base=16) == 16
assert str(b"abc", encoding="utf-8") == "abc"
assert list(zip([1], [2], strict=True)) == [(1, 2)]
assert list(enumerate(["a"], start=5)) == [(5, "a")]
assert math.isclose(1.0, 1.0 + 1e-10, rel_tol=1e-9)
assert math.nextafter(1.0, 2.0, steps=0) == 1.0
assert cmath.isclose(1+0j, 1+1e-10j, rel_tol=1e-9)
assert complex(real=1, imag=2) == 1 + 2j
assert dict(a=1, b=2) == {"a": 1, "b": 2}
assert "hello {name}".format(name="world") == "hello world"
assert (1).to_bytes(2, byteorder="big") == b"\x00\x01"
assert int.from_bytes(b"\x00\x01", byteorder="big") == 1
assert "a,b,c".split(sep=",", maxsplit=1) == ["a", "b,c"]
assert b"a,b,c".split(sep=b",", maxsplit=1) == [b"a", b"b,c"]

# 3. Bound/unbound builtin methods with bogus kwargs must also raise TypeError
for fn, args, kw in [
    (list.append, ([], 1), {"x": 1}),
    ([].append, (), {"x": 1}),
    (str.upper, ("a",), {"x": 1}),
    ("a".upper, (), {"x": 1}),
    (dict.get, ({}, "a"), {"default": 1}),
    ({}.get, ("a",), {"default": 1}),
]:
    try:
        fn(*args, **kw)
        raise AssertionError(f"{fn!r} unexpectedly accepted kwargs {kw!r}")
    except TypeError:
        pass

print("builtin kwargs ok")
