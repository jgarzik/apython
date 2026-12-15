"""Verify native _thread.lock type contract, edge cases, and interrupt_main delivery."""

import _thread
import threading
import weakref


lk = _thread.allocate_lock()
T = type(lk)
print("type:", T.__module__, T.__name__, T.__qualname__)
print("has_del:", "__del__" in T.__dict__)
print("allocate_lock_callable_type:", type(_thread.allocate_lock).__name__)

# Disallow direct instantiation
try:
    T()
except TypeError as e:
    print("disallow_init:", type(e).__name__, e)
else:
    print("disallow_init: ALLOWED")

# Immutable type
try:
    T.extra_attr = 1
except TypeError as e:
    print("immutable:", type(e).__name__)
else:
    print("immutable: MUTABLE")

# Weakref support
r = weakref.ref(lk)
print("weakref_alive:", r() is lk)

# Basic acquire/release/locked/context-manager/repr
print("locked0:", lk.locked(), repr(lk).startswith("<unlocked _thread.lock object at 0x"))
print("acq:", lk.acquire())
print("locked1:", lk.locked(), repr(lk).startswith("<locked _thread.lock object at 0x"))
print("acq_nonblock:", lk.acquire(False))
lk.release()
print("locked2:", lk.locked())

with lk as entered:
    print("cm:", entered, lk.locked())
print("after_cm:", lk.locked())

# Keyword and edge-case arguments
print("kw_ok:", lk.acquire(blocking=False, timeout=-1))
lk.release()
print("neg1_float:", lk.acquire(True, -1.0))
lk.release()
print("zero_tmo:", lk.acquire(True, 0))
lk.release()

for label, fn in [
    ("unacquired_release", lambda: lk.release()),
    ("nonblock_tmo", lambda: lk.acquire(False, 0)),
    ("neg_tmo", lambda: lk.acquire(True, -0.5)),
    ("nan_tmo", lambda: lk.acquire(True, float("nan"))),
    ("inf_tmo", lambda: lk.acquire(True, float("inf"))),
    ("big_tmo", lambda: lk.acquire(True, _thread.TIMEOUT_MAX + 1)),
    ("str_tmo", lambda: lk.acquire(True, "1")),
    ("kw_dup", lambda: lk.acquire(True, blocking=True)),
    ("kw_bad", lambda: lk.acquire(foo=1)),
    ("too_many", lambda: lk.acquire(True, -1, 0)),
    ("release_arg", lambda: lk.release(1)),
    ("locked_arg", lambda: lk.locked(1)),
]:
    try:
        fn()
        print(label, "NO_ERROR")
    except Exception as e:
        print(label, type(e).__name__)

# Subthread interrupt_main must never be swallowed by lock finalization.
# Gate interrupt_main on an Event so t.start()'s internal self._started.wait()
# finishes before SIGINT arrives (avoiding the free-threaded Condition.wait()
# _acquire_restore() window in stdlib/threading.py).
for _ in range(30):
    go = threading.Event()

    def _fire():
        go.wait()
        _thread.interrupt_main()

    t = threading.Thread(target=_fire)
    t.start()
    got_ki = False
    try:
        go.set()
        t.join()
    except KeyboardInterrupt:
        got_ki = True
    t.join()
    if not got_ki:
        print("interrupt_main: MISSED")
        break
else:
    print("interrupt_main: OK")
