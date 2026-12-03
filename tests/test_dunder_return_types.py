"""Regression tests for __hash__, __int__, __index__, and __float__ return type checking."""
import cmath
import math
import operator


class IdxOnly:
    def __index__(self):
        return 7


class BadStr:
    def __hash__(self): return "x"
    def __int__(self): return "x"
    def __index__(self): return "x"
    def __float__(self): return "x"


class BadNone:
    def __hash__(self): return None
    def __int__(self): return None
    def __index__(self): return None
    def __float__(self): return None


class BadFloat:
    def __hash__(self): return 1.5
    def __int__(self): return 1.5
    def __index__(self): return 1.5
    def __float__(self): return 1


class HashIdx:
    def __hash__(self): return IdxOnly()


for cls in (BadStr, BadNone, BadFloat):
    for label, fn in (
        ("hash", hash),
        ("dict", lambda o: {o: 1}),
        ("int", int),
        ("index", operator.index),
        ("slice", lambda o: [1, 2][o]),
        ("float", float),
        ("math.sin", math.sin),
        ("cmath.sin", cmath.sin),
    ):
        try:
            fn(cls())
            assert False, f"{cls.__name__} {label} did not raise"
        except TypeError as e:
            print(cls.__name__, label, str(e))

# __hash__ must reject objects that only define __index__
try:
    hash(HashIdx())
    assert False
except TypeError as e:
    print("HashIdx", str(e))

# __hash__ returning int64 values directly (preserving 64-bit hashes like hash(str))
# and falling back to int_hash only on int64 overflow
for val in (0, 1, -1, True, False, 2**61, 2**62, 2**63 - 1, -(2**63)):
    class H:
        def __hash__(self, v=val):
            return v
    expected = -2 if val == -1 else int(val)
    assert hash(H()) == expected, (val, hash(H()), expected)

for val in (2**63, -(2**63) - 1, 2**65, -(2**65), 10**100):
    class H:
        def __hash__(self, v=val):
            return v
    assert hash(H()) == hash(val), (val, hash(H()), hash(val))

class StrHashProxy:
    def __init__(self, s):
        self.s = s
    def __hash__(self):
        return hash(self.s)
    def __eq__(self, other):
        return self.s == other

assert hash(StrHashProxy("hello")) == hash("hello")
assert {StrHashProxy("hello"): 42}["hello"] == 42

print("OK")
