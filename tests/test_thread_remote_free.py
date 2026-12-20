# An object one thread made and another thread dropped last.
#
# The creating thread owns the object's biased refcount, so a remote final
# decrement needs it merged.  Two things went wrong: a blocked owner never
# merged, so the object outlived its last reference until the owner woke; and
# an owner that merged inside `with lock:` ran weakref callbacks and __del__
# while holding the lock, deadlocking against a callback that takes it.
# CPython runs both in the thread that dropped the object.
import queue
import select
import socket
import sys
import threading
import time
import weakref
from concurrent.futures import ThreadPoolExecutor

LIMIT = 20


class Obj:
    def method(self):
        pass


def watchdog():
    print("DEADLOCK in", stage, flush=True)
    import os
    os._exit(1)


timer = threading.Timer(50, watchdog)
timer.daemon = True
timer.start()


def dropper(box, gate, done):
    """Drop box's object once gate opens, then stay alive without exiting."""
    gate.wait()
    obj = box.pop()
    obj.method()
    del obj
    done.wait()


def drop_while(block, pause):
    """True if the object died while this thread was inside block()."""
    died = []
    obj = Obj()
    ref = weakref.ref(obj, lambda _: died.append(time.monotonic()))
    box, gate, done = [obj], threading.Event(), threading.Event()
    del obj
    t = threading.Thread(target=dropper, args=(box, gate, done))
    t.start()
    threading.Timer(pause, gate.set).start()
    block()
    woke = time.monotonic()
    done.set()
    t.join()
    return bool(died) and died[0] < woke


stage = "blocked owner"
r, w = socket.socketpair()
poller = select.poll()
poller.register(r, select.POLLIN)
blocks = {
    "sleep": lambda: time.sleep(0.5),
    "lock": lambda: held.acquire(timeout=0.5),
    "event": lambda: threading.Event().wait(0.5),
    "queue": lambda: wait_queue(),
    "select": lambda: select.select([r], [], [], 0.5),
    "poll": lambda: poller.poll(500),
}
held = threading.Lock()
held.acquire()


def wait_queue():
    try:
        queue.SimpleQueue().get(timeout=0.5)
    except queue.Empty:
        pass


for name, block in blocks.items():
    print(name, drop_while(block, 0.1))
held.release()
r.close()
w.close()

# The callback sets the very event the owner is waiting on, so it takes the
# condition lock the owner may be holding at that moment.
stage = "executor"
late = 0
with ThreadPoolExecutor(2) as pool:
    for i in range(400):
        obj, gone = Obj(), threading.Event()
        ref = weakref.ref(obj, lambda _, gone=gone: gone.set())
        pool.submit(obj.method)
        del obj
        late += not gone.wait(LIMIT)
print("executor late:", late)

# A finalizer that needs a lock the owner holds in running code.
stage = "lock held"
lock = threading.Lock()
count = [0]


class Closer:
    def __del__(self):
        with lock:
            count[0] += 1


jobs = queue.SimpleQueue()


def worker():
    while jobs.get() is not None:
        pass


t = threading.Thread(target=worker)
t.start()
for i in range(3000):
    jobs.put(Closer())
    with lock:
        for _ in range(20):
            pass
jobs.put(None)
t.join()
for _ in range(1000):
    if count[0] == 3000:
        break
    time.sleep(0.01)
print("finalized:", count[0])

# Replacing a module global frees the old value there and then, whether or not
# another thread runs and the global's readers are warm.
stage = "globals"
glob = None


def read_glob():
    return glob


def replace_late(clear):
    global glob
    late = 0
    for _ in range(200):
        glob = Obj()
        ref = weakref.ref(read_glob())
        clear()
        late += ref() is not None
    return late


def overwrite():
    global glob
    glob = None


def delete():
    global glob
    del glob


def overwrite_outer():
    global glob
    glob = [Obj()]
    ref = weakref.ref(read_glob()[0])
    glob = "text"
    return ref() is not None


stop = threading.Event()
idle = threading.Thread(target=stop.wait)
idle.start()
print("overwrite late:", replace_late(overwrite))
print("delete late:", replace_late(delete))
print("nested late:", sum(overwrite_outer() for _ in range(200)))
stop.set()
idle.join()

# A nested function that ran in another thread dies with its last reference,
# and so does what it captured.
stage = "closures"


def capture(kind):
    obj = Obj()
    if kind == "cell":
        func = lambda: obj
    else:
        func = lambda obj=obj: obj
    return func, weakref.ref(obj)


for kind in "cell", "default":
    late = 0
    with ThreadPoolExecutor(2) as pool:
        for _ in range(200):
            func, ref = capture(kind)
            pool.submit(func).result()
            del func
            end = time.monotonic() + 5
            while ref() is not None and time.monotonic() < end and not late:
                pass
            late += ref() is not None
    print(kind, "late:", late)

# Locks this thread abandoned while holding them must not stop later merges.
stage = "abandoned locks"
for _ in range(5):
    threading.Lock().acquire()
    threading.RLock().acquire()
    threading.Condition().acquire()
handed = threading.Lock()
for _ in range(5):
    handed.acquire()
    helper = threading.Thread(target=handed.release)
    helper.start()
    helper.join()
died = []
obj = Obj()
ref = weakref.ref(obj, died.append)
box, gate, done = [obj], threading.Event(), threading.Event()
del obj
t = threading.Thread(target=dropper, args=(box, gate, done))
t.start()
gate.set()
end = time.monotonic() + LIMIT
while not died and time.monotonic() < end:
    pass
done.set()
t.join()
print("merged while running:", len(died))
timer.cancel()
