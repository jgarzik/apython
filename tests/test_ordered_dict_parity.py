"""Parity tests for _collections.OrderedDict and GC traversal of dict subclasses."""
import collections
import gc
import operator
import pickle
import sys
import weakref


# 1. Reference cycle through dict subclass and OrderedDict must be collected
class MyDict(dict):
    pass


class HolderDict:
    d = MyDict()


HolderDict.d[HolderDict] = None
r1 = weakref.ref(HolderDict)
del HolderDict
gc.collect()
assert r1() is None, "dict subclass reference cycle leaked"


class HolderOD:
    od = collections.OrderedDict()


HolderOD.od[HolderOD] = None
r2 = weakref.ref(HolderOD)
del HolderOD
gc.collect()
assert r2() is None, "OrderedDict reference cycle leaked"


# 2. Clean instance __dict__ on OrderedDict
od = collections.OrderedDict([("c", 1), ("b", 2), ("a", 3)])
assert vars(od) == {}, vars(od)

# 3. Pickling of OrderedDict iterators without consuming them
for method_name in ("keys", "values", "items"):
    meth = getattr(od, method_name)
    expected = list(meth())[1:]
    for proto in range(pickle.HIGHEST_PROTOCOL + 1):
        it = iter(meth())
        next(it)
        data = pickle.dumps(it, proto)
        restored = pickle.loads(data)
        assert list(restored) == expected
        assert list(it) == expected

# 4. Mutation detection during iteration (move_to_end, insert, delete)
od2 = collections.OrderedDict.fromkeys("abcde")
for mut in (
    lambda d, k: d.move_to_end(k),
    lambda d, k: d.__setitem__("f", None),
    lambda d, k: d.__delitem__("c"),
):
    try:
        for k in od2:
            mut(od2, k)
        assert False, "expected RuntimeError"
    except RuntimeError:
        pass
assert list(od2) == list("bdeaf")


# 5. Issue 119004: mutation during OrderedDict.__eq__
class TriggerKey:
    count = 0

    def __init__(self, cb, trigger=1):
        self._cb = cb
        self._trigger = trigger

    def __hash__(self):
        return 1

    def __eq__(self, other):
        if isinstance(other, TriggerKey):
            if TriggerKey.count == self._trigger:
                self._cb()
            TriggerKey.count += 1
            return True
        return NotImplemented


if sys.version_info >= (3, 12, 5):
    TriggerKey.count = 0
    d1 = collections.OrderedDict()
    d2 = collections.OrderedDict()
    k1 = TriggerKey(lambda: d1.clear())
    d1[0] = None
    d1[k1] = None
    d1[4.2] = None
    d2[0] = None
    d2[TriggerKey(lambda: None)] = None
    d2[4.2] = None
    try:
        operator.eq(d1, d2)
        assert False, "expected RuntimeError on clear during __eq__"
    except RuntimeError as e:
        assert "OrderedDict mutated during iteration" in str(e), str(e)

print("OK")
