# Native _thread._local: immutable builtin type, subclassable, weakrefable,
# per-thread dict isolation, lazy subclass __init__, data descriptors/__slots__,
# __dict__ read-only, deterministic thread-exit and local-GC cleanup.

import _thread
import gc
import threading
import weakref

print("module:", _thread._local.__module__, "name:", _thread._local.__name__)
try:
    _thread._local.foo = 1
    print("immutable: NO")
except TypeError as e:
    print("immutable:", type(e).__name__)

for fn in (lambda: _thread._local(1), lambda: _thread._local(a=1)):
    try:
        fn()
        print("init args: NO")
    except TypeError as e:
        print("init args:", str(e))

loc = _thread._local()
loc.x = 10
assert loc.x == 10
assert loc.__dict__ == {"x": 10}
try:
    loc.__dict__ = {}
    print("set dict: NO")
except AttributeError as e:
    print("set dict:", str(e))
try:
    del loc.__dict__
    print("del dict: NO")
except AttributeError as e:
    print("del dict:", str(e))

del loc.x
assert loc.__dict__ == {}
try:
    del loc.x
    print("del missing: NO")
except AttributeError:
    print("del missing: AttributeError")

# Weakref + GC cycle cleanup
loc.cycle = loc
wloc = weakref.ref(loc)
del loc
gc.collect()
assert wloc() is None
print("cycle gc: ok")

# Subclass with __init__ args/kwargs, @property, __getattr__
init_calls = []


class SubLocal(_thread._local):
    def __init__(self, a, b=2):
        init_calls.append((threading.current_thread().name, a, b))
        self.a = a
        self.b = b

    @property
    def total(self):
        return self.a + self.b

    def __getattr__(self, name):
        if name == "fallback":
            return 999
        raise AttributeError(name)


sl = SubLocal(10, b=5)
assert len(init_calls) == 1
assert sl.a == 10 and sl.b == 5 and sl.total == 15 and sl.fallback == 999
assert sl.__dict__ == {"a": 10, "b": 5}

worker_seen = []


def w1():
    worker_seen.append((sl.a, sl.b, sl.total, sl.fallback))
    sl.a = 100
    worker_seen.append(sl.total)


t = threading.Thread(target=w1, name="w1")
t.start()
t.join()
assert sl.a == 10 and sl.total == 15
assert len(init_calls) == 2
print("subclass:", worker_seen)

# Subclass with __slots__ (shared slot + per-thread dict)
class SlottedLocal(_thread._local):
    __slots__ = ("shared",)


sll = SlottedLocal()
sll.shared = "S"
sll.priv = "main"
slot_seen = []


def w2():
    slot_seen.append((sll.shared, hasattr(sll, "priv")))
    sll.priv = "worker"
    slot_seen.append((sll.priv, sll.__dict__))


t2 = threading.Thread(target=w2)
t2.start()
t2.join()
assert sll.priv == "main" and sll.__dict__ == {"priv": "main"}
print("slotted:", slot_seen)

# Subclass overriding __getattribute__/__setattr__/__delattr__ with super()
log = []


class HookedLocal(_thread._local):
    def __getattribute__(self, name):
        log.append(("get", name))
        return super().__getattribute__(name)

    def __setattr__(self, name, value):
        log.append(("set", name))
        return super().__setattr__(name, value)

    def __delattr__(self, name):
        log.append(("del", name))
        return super().__delattr__(name)


hl = HookedLocal()
hl.k = 1
assert hl.k == 1
del hl.k
print("hooks:", log)

# Failing __init__ retries on next access
attempts = [0]


class FlakyLocal(_thread._local):
    def __init__(self):
        attempts[0] += 1
        if attempts[0] == 2:
            raise ValueError("boom")
        self.ok = attempts[0]


fl = FlakyLocal()
assert fl.ok == 1
fl_res = []


def w3():
    try:
        _ = fl.ok
    except ValueError as e:
        fl_res.append(str(e))
    fl_res.append(fl.ok)


t3 = threading.Thread(target=w3)
t3.start()
t3.join()
print("flaky init:", fl_res)

# Deterministic cleanup on thread exit AND on local deletion
class Sentinel:
    pass


loc_clean = _thread._local()
w_thread_obj = [None]


def w4():
    o = Sentinel()
    w_thread_obj[0] = weakref.ref(o)
    loc_clean.obj = o


t4 = threading.Thread(target=w4)
t4.start()
t4.join()
gc.collect()
assert w_thread_obj[0]() is None
print("thread-exit cleanup: ok")

o_main = Sentinel()
w_main = weakref.ref(o_main)
loc_clean.obj = o_main
del o_main
del loc_clean
gc.collect()
assert w_main() is None
print("local-delete cleanup: ok")
