# Native _thread.RLock: immutable builtin type, subclassable, weakrefable,
# reentrant acquire/release/timeout, _release_save/_acquire_restore,
# _is_owned, _recursion_count, _at_fork_reinit, repr, and Condition usage.

import _thread
import gc
import threading
import weakref

# Type surface & immutability
print("module:", _thread.RLock.__module__, "name:", _thread.RLock.__name__)
print("acquire type:", type(_thread.RLock.acquire).__name__)
try:
    _thread.RLock.foo = 1
    print("immutable: NO")
except TypeError as e:
    print("immutable:", type(e).__name__)

# Constructor argument rejection on base type
for fn in (lambda: _thread.RLock(1), lambda: _thread.RLock(a=1)):
    try:
        fn()
        print("bad ctor: NO")
    except TypeError as e:
        print("bad ctor:", type(e).__name__)

# Basic reentrant behavior
r = _thread.RLock()
print("unlocked:", r._is_owned(), r._recursion_count())
assert repr(r).startswith("<unlocked _thread.RLock object owner=0 count=0 at 0x")
assert r.acquire() is True
assert r._is_owned() is True
assert r._recursion_count() == 1
assert repr(r).startswith(f"<locked _thread.RLock object owner={_thread.get_ident()} count=1 at 0x")
assert r.acquire(blocking=False) is True
assert r._recursion_count() == 2
with r:
    assert r._recursion_count() == 3
assert r._recursion_count() == 2

# Invalid timeout while already owned must still raise ValueError
try:
    r.acquire(blocking=False, timeout=1.0)
    print("nonblock tmo: NO")
except ValueError as e:
    print("nonblock tmo:", str(e))

# _release_save / _acquire_restore
state = r._release_save()
assert state == (2, _thread.get_ident())
assert r._is_owned() is False
assert r._recursion_count() == 0
try:
    r._release_save()
    print("double release_save: NO")
except RuntimeError as e:
    print("double release_save:", str(e))

r._acquire_restore(state)
assert r._is_owned() is True
assert r._recursion_count() == 2
r.release()
r.release()
assert r._is_owned() is False
try:
    r.release()
    print("extra release: NO")
except RuntimeError as e:
    print("extra release:", str(e))

# Bad _acquire_restore args
try:
    r._acquire_restore((1,))
    print("bad restore: NO")
except TypeError as e:
    print("bad restore:", type(e).__name__)

# Weakref support
wr = weakref.ref(r)
assert wr() is r
del r
gc.collect()
assert wr() is None
print("weakref: ok")

# Subclassing with custom __init__ and attributes (and cycle GC)
class SubRLock(_thread.RLock):
    def __init__(self, label):
        self.label = label


sub = SubRLock("abc")
assert sub.label == "abc"
assert repr(sub).startswith("<unlocked SubRLock object owner=0 count=0 at 0x")
with sub:
    assert sub._is_owned() is True
    assert sub._recursion_count() == 1
sub.self_ref = sub
wsub = weakref.ref(sub)
del sub
gc.collect()
assert wsub() is None
print("subclass+gc: ok")

# Cross-thread contention & timeout
r2 = _thread.RLock()
r2.acquire()
results = []


def worker():
    results.append(r2._is_owned())
    results.append(r2._recursion_count())
    results.append(r2.acquire(blocking=False))
    results.append(r2.acquire(timeout=0.01))
    try:
        r2.release()
        results.append("no-err")
    except RuntimeError:
        results.append("RuntimeError")
    r2.acquire()
    results.append(r2._is_owned())
    results.append(r2._recursion_count())
    r2.release()


t = threading.Thread(target=worker)
t.start()
import time
time.sleep(0.05)
r2.release()
t.join()
print("cross-thread:", results)

# _at_fork_reinit
r3 = _thread.RLock()
r3.acquire()
r3._at_fork_reinit()
assert r3._is_owned() is False
assert r3._recursion_count() == 0
assert r3.acquire(blocking=False) is True
r3.release()
print("at_fork_reinit: ok")
