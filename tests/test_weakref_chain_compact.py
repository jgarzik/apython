# A dead reference must leave its referent's chain, not a hole in it.
#
# Each `weakref.ref(x)` whose result is dropped at once dies at once.  When the
# chain kept a NULL hole for each, the next creation scanned every hole before
# appending, so N creations against one live referent cost O(N^2): 300,000 took
# 21 seconds against CPython's 28 ms.  The order and the head the survivors
# report must still be CPython's.
import time
import weakref


class A:
    pass


def churn(n):
    keep = A()
    s = time.perf_counter()
    for _ in range(n):
        weakref.ref(keep)
        weakref.ref(keep, lambda r: None)
    return time.perf_counter() - s, keep


elapsed, keep = churn(200000)
print("linear churn:", elapsed < 2.0)
print("count after churn:", weakref.getweakrefcount(keep))

# Survivors keep creation order around the deaths, and __weakref__ is the
# callback-free one.
cb = lambda r: None
r1 = weakref.ref(keep, cb)
tmp = [weakref.ref(keep, cb) for _ in range(5)]
r2 = weakref.ref(keep)
r3 = weakref.ref(keep, cb)
del tmp
refs = weakref.getweakrefs(keep)
print("count:", len(refs), weakref.getweakrefcount(keep))
print("order:", [r is r2 for r in refs], [r is r1 for r in refs],
      [r is r3 for r in refs])
print("head is basic:", keep.__weakref__ is r2)
print("basic reused:", weakref.ref(keep) is r2)
del r2
print("head after basic dies:", keep.__weakref__ is r1)
print("all alive:", all(r() is keep for r in weakref.getweakrefs(keep)))
del keep
print("dead:", r1() is None, r3() is None)

# Callbacks run from the head of the chain when the referent dies: callback
# references newest first.
order = []
keep = A()
refs = [weakref.ref(keep, lambda r, i=i: order.append(i)) for i in range(4)]
basic = weakref.ref(keep)
del refs[1]
del keep
print("death order:", order)
