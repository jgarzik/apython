"""Regression tests for range() __index__ validation, bigint bounds, and non-exact-int membership."""

import sys
import warnings


class BadIndex:
    def __index__(self):
        return "not a number"


class GoodIndex:
    def __init__(self, n):
        self.n = n

    def __index__(self):
        return self.n


class MyInt(int):
    pass


class AlwaysEqInt(int):
    def __eq__(self, other):
        return True


class AlwaysEq:
    def __eq__(self, other):
        return True


# 1. Invalid __index__ return type must raise TypeError, never crash.
try:
    range(BadIndex())
    assert False, "expected TypeError"
except TypeError as e:
    assert "non-int" in str(e), str(e)

# 2. __index__ returning bignum and int subclass wrapping bignum.
big = 2 * sys.maxsize
assert list(range(GoodIndex(big), GoodIndex(big + 2))) == [big, big + 1]
with warnings.catch_warnings():
    warnings.simplefilter("ignore", DeprecationWarning)
    assert list(range(GoodIndex(MyInt(big)), GoodIndex(MyInt(big + 2)))) == [big, big + 1]

# 3. Exact int/bool arithmetic vs int-subclass/float/custom __eq__ walk.
assert AlwaysEqInt(11) in range(10)
assert range(10).count(AlwaysEqInt(11)) == 10
assert range(10).index(AlwaysEqInt(11)) == 0
assert range(10).count(AlwaysEq()) == 10
assert range(10).index(AlwaysEq()) == 0
assert range(10).count(2.0) == 1
assert range(10).index(2.0) == 2

# 4. Wide exact int must not truncate to int64 in narrow range.
assert (1 << 64) not in range(10)
assert range(10).count(1 << 64) == 0
try:
    range(10).index(1 << 64)
    assert False, "expected ValueError"
except ValueError:
    pass

# 5. Near-INT64_MIN/MAX bounds must not overflow narrow int64 arithmetic.
r_rev = reversed(range(-4294967298, -(2**63), -(2**63)))
assert list(r_rev) == [-4294967298]

r_span = range(-(2**63 - 1), 2**63 - 1)
assert -(2**63 - 1) in r_span
assert (2**63 - 2) in r_span
assert r_span[0] == -(2**63 - 1)
assert r_span[-1] == 2**63 - 2

# 6. Non-int in wide range must not leak a TypeError or crash.
r_wide = range(1 << 100, (1 << 100) + 3)
assert "x" not in r_wide
assert r_wide.count("x") == 0
assert AlwaysEq() in r_wide
assert r_wide.count(AlwaysEq()) == 3
assert r_wide.index(AlwaysEq()) == 0

# 7. range_iterator and longrange_iterator __reduce__, __setstate__, __length_hint__
import pickle

it = iter(range(10, 20, 2))
it.__setstate__(2)
assert list(it) == [14, 16, 18]

it = reversed(range(10, 20, 2))
it.__setstate__(3)
assert list(it) == [12, 10]

it = iter(range(2**32 + 2))
it.__setstate__(2**32 + 1)
it2 = pickle.loads(pickle.dumps(it))
assert next(it2) == 2**32 + 1

it = iter(range(-2**65, 20, 2))
it.__setstate__(2**64 + 7)
assert list(it) == [14, 16, 18]

it = reversed(range(10, 2**65, 2))
it.__setstate__(2**64 - 7)
assert list(it) == [12, 10]

r_ex = range(2**65, 2**65 + 2)
it = iter(r_ex)
assert next(it) == 2**65
assert it.__length_hint__() == 1
it2 = pickle.loads(pickle.dumps(it))
assert list(it2) == [2**65 + 1]
assert next(it) == 2**65 + 1
it3 = pickle.loads(pickle.dumps(it))
assert list(it3) == []

print("RANGE_BIGINT_OK")
