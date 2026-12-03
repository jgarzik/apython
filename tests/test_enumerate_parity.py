"""Regression tests for enumerate GMP start, subclassing, and reversed length_hint."""
import operator
import pickle
import sys


# 1. Arbitrary-precision (GMP) start values, including across int64 / SmallInt boundaries
big = sys.maxsize + 1
assert list(enumerate("abc", start=big)) == [(big, "a"), (big + 1, "b"), (big + 2, "c")]
assert list(enumerate("abc", big)) == [(big, "a"), (big + 1, "b"), (big + 2, "c")]

huge = 10**40
assert list(enumerate("xy", start=huge)) == [(huge, "x"), (huge + 1, "y")]
assert list(enumerate("xy", start=-huge)) == [(-huge, "x"), (-huge + 1, "y")]

# SmallInt -> GMP promotion during iteration
edge = (1 << 46) - 2
assert list(enumerate("abcd", start=edge)) == [
    (edge, "a"),
    (edge + 1, "b"),
    (edge + 2, "c"),
    (edge + 3, "d"),
]

# Pickle round-trip of enumerate with huge start
e = enumerate(["p", "q", "r"], start=huge)
assert next(e) == (huge, "p")
e2 = pickle.loads(pickle.dumps(e))
assert list(e2) == [(huge + 1, "q"), (huge + 2, "r")]

# 2. __index__ and int subclass as start (yields exact int)
class MyInt(int):
    pass

class MyIdx:
    def __init__(self, v):
        self.v = v
    def __index__(self):
        return self.v

r1 = list(enumerate("a", MyInt(5)))
assert r1 == [(5, "a")] and type(r1[0][0]) is int
r2 = list(enumerate("a", MyIdx(huge)))
assert r2 == [(huge, "a")] and type(r2[0][0]) is int

# 3. Subclassing enumerate preserves subclass type and supports attributes
class MyEnum(enumerate):
    pass

me = MyEnum("ab", start=10)
assert type(me) is MyEnum
assert isinstance(me, enumerate)
me.tag = "custom"
assert me.tag == "custom"
assert list(me) == [(10, "a"), (11, "b")]

# 4. reversed.__length_hint__ calls __len__ dynamically and propagates errors
class WeirdSeq:
    called = False
    def __len__(self):
        if not self.called:
            self.called = True
            return 10
        raise ZeroDivisionError
    def __getitem__(self, i):
        return i

r = reversed(WeirdSeq())
try:
    operator.length_hint(r)
    assert False, "expected ZeroDivisionError"
except ZeroDivisionError:
    pass

print("OK")
