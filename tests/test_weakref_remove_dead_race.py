# Regression test for _weakref._remove_dead_weakref atomicity (Issue #28427):
# deleting a dead weakref must not remove a freshly overwritten live entry.
import gc
import threading
import time
import weakref
import _weakref

class RefCycle:
    def __init__(self):
        self.cycle = self

# 1. Direct _remove_dead_weakref check: dead ref removed, live ref preserved.
d = {}
obj1 = RefCycle()
r1 = weakref.ref(obj1)
d["k"] = r1
del obj1
gc.collect()
assert r1() is None
_weakref._remove_dead_weakref(d, "k")
assert "k" not in d

obj2 = RefCycle()
r2 = weakref.ref(obj2)
d["k"] = r2
_weakref._remove_dead_weakref(d, "k")
assert d["k"] is r2
del obj2

# 2. Concurrent WeakValueDictionary overwrite vs background GC thread.
wvd = weakref.WeakValueDictionary()
stop = False
def collector():
    while not stop:
        gc.collect()
        time.sleep(0.0001)

t = threading.Thread(target=collector)
t.start()
try:
    for _ in range(5000):
        o = RefCycle()
        wvd[10] = o
        assert len(wvd) == 1
        o = None
finally:
    stop = True
    t.join()

print("weakref_remove_dead: ok")
