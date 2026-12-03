# Regression tests for set/frozenset parity:
# 1. set_iterator GC cycle collection
# 2. cyclical repr (<type>(...))
# 3. dict key hash reuse (no rehash in set(d)/frozenset(d)/subclasses)
# 4. set.remove() KeyError carries the exact key (no tuple unpacking)
# 5. set.__init__() clears existing elements and checks arity
# 6. frozenset.intersection() returns a new frozenset; FrozenSetSubclass arity
import gc
import weakref

# 1. GC cycle through set_iterator
class Holder:
    pass

for mk in (set, frozenset):
    obj = Holder()
    ref = weakref.ref(obj)
    c = mk([obj, 1])
    obj.it = iter(c)
    del obj, c
    gc.collect()
    assert ref() is None, f"cycle not collected for {mk}"

# 2. Cyclical repr
class Elem:
    def __init__(self, target):
        self.target = target
    def __repr__(self):
        return repr(self.target)

class SetSub(set):
    pass

class FrozenSub(frozenset):
    pass

s = set()
s.add(Elem(s))
assert repr(s) == "{set(...)}", repr(s)

ss = SetSub()
ss.add(Elem(ss))
assert repr(ss) == "SetSub({SetSub(...)})", repr(ss)

e = Elem(None)
fs = frozenset([e])
e.target = fs
assert repr(fs) == "frozenset({frozenset(...)})", repr(fs)

e2 = Elem(None)
fss = FrozenSub([e2])
e2.target = fss
assert repr(fss) == "FrozenSub({FrozenSub(...)})", repr(fss)

# 3. Do not rehash dict keys
class CountHash:
    def __init__(self, v):
        self.v = v
        self.hashes = 0
    def __hash__(self):
        self.hashes += 1
        return hash(self.v)
    def __eq__(self, other):
        return isinstance(other, CountHash) and self.v == other.v

for cls in (set, frozenset, SetSub, FrozenSub):
    items = [CountHash(i) for i in range(5)]
    d = dict.fromkeys(items)
    assert sum(x.hashes for x in items) == 5
    res = cls(d)
    assert len(res) == 5
    res.difference(d)
    if hasattr(res, "symmetric_difference_update"):
        res.symmetric_difference_update(d)
    assert sum(x.hashes for x in items) == 5, (cls, [x.hashes for x in items])

items = [CountHash(i) for i in range(5)]
d = dict.fromkeys(items)
assert sum(x.hashes for x in items) == 5
d2 = dict.fromkeys(set(d))
d3 = dict.fromkeys(frozenset(d), 123)
d4 = dict.fromkeys(d, 123)
assert sum(x.hashes for x in items) == 5, [x.hashes for x in items]
assert d3 == d4

class FrozenWithInit(frozenset):
    def __init__(self, arg, extra=None):
        self.extra = extra

fwi = FrozenWithInit([1, 2], extra=9)
assert set(fwi) == {1, 2} and fwi.extra == 9

# 4. set.remove() KeyError carries exact key
for key in ("Q", (1, 2), {3, 4}):
    try:
        set().remove(key)
        assert False
    except KeyError as exc:
        assert exc.args == (key,), (key, exc.args)
        assert exc.args[0] is key

# 5. set.__init__() clears existing elements and rejects >1 arg
s = {1, 2, 3}
s.__init__([4])
assert s == {4}, s
s.__init__(s)
assert s == set(), s
try:
    set().__init__([], 2)
    assert False
except TypeError:
    pass

# 6. frozenset.intersection() returns distinct object; FrozenSub rejects >1 arg
f = frozenset("abc")
z = f.intersection()
assert z == f and z is not f
try:
    FrozenSub([], 2)
    assert False
except TypeError:
    pass

print("OK")
