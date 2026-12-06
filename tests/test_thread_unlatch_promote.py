# Regression tests for sharded-RC promotion and rt_threaded unlatching:
# 1. Forking from a worker thread, spawning a child thread, and joining must
#    unlatch cleanly without livelocking on pending rc_promote_buf entries.
# 2. Dropping a foreign-owned TYPE_FLAG_SHARDED_RC callable across thread exit
#    must not livelock rt_try_unlatch_threading.
# 3. Concurrent creation and cross-thread destruction of callables/types must
#    not dereference a freed object in obj_decref_shared.
import os
import threading
import gc
import warnings

warnings.filterwarnings("ignore", category=DeprecationWarning)

# 1. Worker creates functions/classes, hands them to main, exits, then main
# drops them while unlatching back to single-threaded mode.
for _ in range(10):
    holder = []
    def mk():
        for i in range(32):
            def f(x=i):
                return x
            holder.append(f)
    t = threading.Thread(target=mk)
    t.start()
    t.join()
    holder.clear()
print("unlatch_foreign_callables: ok")

# 2. Fork from a worker thread, spawn and join a thread in the child.
def joiningfunc(mainthread):
    mainthread.join()

main_thread = threading.current_thread()
child_status = []

def fork_worker():
    pid = os.fork()
    if pid != 0:
        _, st = os.waitpid(pid, 0)
        child_status.append(st)
        return
    t = threading.Thread(target=joiningfunc, args=(main_thread,))
    t.start()
    t.join()
    os._exit(0)

w = threading.Thread(target=fork_worker)
w.start()
w.join()
assert child_status == [0], f"unexpected child status: {child_status}"
print("fork_from_thread_unlatch: ok")

# 3. Concurrent cross-thread drop of short-lived callables (UAF stress).
errs = []
def producer(q_list):
    try:
        for i in range(400):
            def fn(v=i):
                return v
            q_list.append(fn)
    except Exception as e:
        errs.append(e)

def consumer(q_list, done_ev):
    try:
        while not done_ev.is_set() or q_list:
            try:
                fn = q_list.pop()
                fn()
                del fn
            except IndexError:
                pass
    except Exception as e:
        errs.append(e)

for _ in range(5):
    q = []
    done = threading.Event()
    p = threading.Thread(target=producer, args=(q,))
    c1 = threading.Thread(target=consumer, args=(q, done))
    c2 = threading.Thread(target=consumer, args=(q, done))
    c1.start()
    c2.start()
    p.start()
    p.join()
    done.set()
    c1.join()
    c2.join()
gc.collect()
assert not errs, f"errors: {errs}"
print("cross_thread_callable_drop: ok")
