"""Conformance tests for __index__ repeat, iterlen, list.sort del, dictviews, frozenset hash, reduce None."""

import collections.abc
import operator
import pickle


# 1. operator.index on int subclasses & reflected sequence repeat with __index__
class MyInt(int):
    def __index__(self):
        return int(str(self)) + 1

mi = MyInt(7)
print("index MyInt:", operator.index(mi), type(operator.index(mi)).__name__)

class Idx:
    def __init__(self, n):
        self.n = n
    def __index__(self):
        return self.n

idx = Idx(3)
for seq in ([1, 2], (1, 2), "ab", b"ab", bytearray(b"ab")):
    print("repeat:", repr(seq * idx), repr(idx * seq))

class MulAndIdx:
    def __index__(self):
        return 3
    def __mul__(self, other):
        return ("custom_mul", other)

print("mul beats index:", MulAndIdx() * [1])

# 2. length_hint returns 0 on mutated dict/set iterators
d = {1: "a", 2: "b", 3: "c"}
ki = iter(d.keys())
vi = iter(d.values())
ii = iter(d.items())
ri = reversed(d.keys())
d[4] = "d"
print("mutated dict hints:", operator.length_hint(ki), operator.length_hint(vi),
      operator.length_hint(ii), operator.length_hint(ri))

s = {1, 2, 3}
si = iter(s)
s.add(4)
print("mutated set hint:", operator.length_hint(si))

# 3. list.extend and bytearray.extend propagate __len__/__length_hint__ RuntimeError
class BadLen:
    def __iter__(self):
        return iter(range(5))
    def __len__(self):
        raise RuntimeError("bad len")

class BadLengthHint:
    def __iter__(self):
        return iter(range(5))
    def __length_hint__(self):
        raise RuntimeError("bad hint")

class NoneLengthHint:
    def __iter__(self):
        return iter(range(3))
    def __length_hint__(self):
        return NotImplemented

for target_fn, name in ((lambda: [], "list"), (lambda: bytearray(b"x"), "bytearray")):
    for bad in (BadLen(), BadLengthHint()):
        try:
            target_fn().extend(bad)
            print("UNEXPECTED", name, type(bad).__name__)
        except RuntimeError as e:
            print("extend err:", name, type(bad).__name__, str(e))
    t = target_fn()
    t.extend(NoneLengthHint())
    print("extend none hint:", name, repr(t))

# 4. list.sort detects mutation inside key __del__
data = list(range(10))
class SortKiller:
    def __init__(self, x):
        pass
    def __del__(self):
        try:
            del data[:]
            data[:] = range(20)
        except ValueError:
            pass
    def __lt__(self, other):
        return id(self) < id(other)

try:
    data.sort(key=SortKiller)
    print("UNEXPECTED sort ok")
except ValueError as e:
    print("sort del mutated:", str(e))

# 5. dictviews: frozenset & dict_keys returns set, __contains__, Reversible
d1 = {"a": 1, "b": 2}
d2 = {"b": 3, "c": 4}
fs = frozenset(d1.keys())
for op_name, res in (
    ("&", fs & d2.keys()),
    ("|", fs | d2.keys()),
    ("-", fs - d2.keys()),
    ("^", fs ^ d2.keys()),
):
    print("fs op views:", op_name, type(res).__name__, sorted(res))

print("keys __contains__:", d1.keys().__contains__("a"), d1.keys().__contains__("z"))
print("items __contains__:", d1.items().__contains__(("a", 1)))
print("Reversible:",
      isinstance(d1.keys(), collections.abc.Reversible),
      isinstance(d1.values(), collections.abc.Reversible),
      isinstance(d1.items(), collections.abc.Reversible))

# 6. frozenset hash matches collections.abc.Set._hash
for elems in ((), (1,), (1, 2, 3), ("a", "b", 42)):
    f = frozenset(elems)
    print("frozenset hash match:", elems, hash(f) == collections.abc.Set._hash(f))

# 7. __reduce__ = None raises TypeError
class RNone:
    __reduce__ = None

try:
    pickle.dumps(RNone())
    print("UNEXPECTED reduce None ok")
except TypeError:
    print("reduce None raised TypeError")
