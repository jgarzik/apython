# Differential regression tests for gc.freeze(), untracked code & private
# instance dicts, func_clear weakref resurrection, and weakref/proxy semantics.

import gc
import operator
import weakref


# 1. Real gc.freeze() / gc.unfreeze() / gc.get_freeze_count().
gc.collect()
cyc = []
cyc.append(cyc)
gc.freeze()
frozen_n = gc.get_freeze_count()
del cyc
collected_while_frozen = gc.collect()
gc.unfreeze()
after_unfreeze = gc.get_freeze_count()
collected_after_unfreeze = gc.collect()
print("gc_freeze", frozen_n > 0, collected_while_frozen == 0,
      after_unfreeze == 0, collected_after_unfreeze >= 1)


# 2. code objects are not GC-tracked; private instance dicts are traversed inline.
code_obj = compile("1 + 1", "<t>", "eval")
print("code_tracked", gc.is_tracked(code_obj))


class Node:
    pass


gc.collect()
a, b = Node(), Node()
a.peer = b
b.peer = a
del a, b
print("private_dict_cycle_count", gc.collect())


# 3. Weakref callback suppression for cyclic trash + external callback firing.
events = []


class CycleObj:
    def cb(self, _wr):
        events.append("BAD_CYCLE_CB")


c1, c2 = CycleObj(), CycleObj()
c1.other = c2
c2.other = c1
c1.wr = weakref.ref(c2, c1.cb)
c2.wr = weakref.ref(c1, c2.cb)
ext_wr = weakref.ref(CycleObj, lambda _wr: events.append("CLASS_DEAD"))
del c1, c2, CycleObj
gc.collect()
print("cycle_wr_cb", events, ext_wr() is None)


# 4. LIFO callback ordering.
order = []


class Target:
    pass


t = Target()
r1 = weakref.ref(t, lambda _: order.append(1))
r2 = weakref.ref(t, lambda _: order.append(2))
r3 = weakref.ref(t, lambda _: order.append(3))
del t
print("lifo_cb", order)


# 5. WeakValueDictionary with KeyedRef subclass + WeakKeyDictionary cascading delete.
wvd = weakref.WeakValueDictionary()
v1, v2 = Target(), Target()
wvd["a"] = v1
wvd["b"] = v2
del v1
gc.collect()
print("wvd_len", len(wvd), list(wvd.keys()))

wkd = weakref.WeakKeyDictionary()
mutate = False


class Key:
    def __init__(self, v):
        self.v = v

    def __hash__(self):
        return hash(self.v)

    def __eq__(self, other):
        if mutate:
            del keys[-1]
        return self.v == other.v


keys = [Key(i) for i in range(4)]
for k in keys:
    wkd[k] = k.v
del k
keys = list(wkd.keys())
keys.reverse()
mutate = True
loops = 0
for k in keys:
    loops += 1
    del wkd[k]
print("wkd_cascade", loops, len(wkd))


# 6. weakref.ref equality/ordering, subclass non-dedup, getweakrefs order, __module__.
class SubRef(weakref.ref):
    pass


class AlwaysEq:
    def __eq__(self, other):
        return True


o = Target()
sr1 = SubRef(o)
std = weakref.ref(o)
sr2 = SubRef(o)
print("ref_eq_always", std == AlwaysEq())
try:
    _ = std < std
except TypeError:
    print("ref_lt_err", True)
print("ref_sub_count", weakref.getweakrefcount(o), weakref.getweakrefs(o)[0] is std)
print("ref_names", [
    (t.__module__, t.__name__, t.__qualname__)
    for t in (weakref.ReferenceType, weakref.ProxyType, weakref.CallableProxyType)
])


# 7. weakref.proxy: unhashable, __index__, __bytes__, non-iterator next().
class Rich:
    def __index__(self):
        return 17

    def __bytes__(self):
        return b"hello"


r = Rich()
p = weakref.proxy(r)
print("proxy_ops", operator.index(p), bytes(p))
try:
    hash(p)
except TypeError:
    print("proxy_unhashable", True)
try:
    next(p)
except TypeError as e:
    print("proxy_bad_next", "Weakref proxy referenced a non-iterator" in str(e))
