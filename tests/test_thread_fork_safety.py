# Multi-threaded fork() and subprocess.Popen fork-safety regression tests.
import collections
import gc
import os
import subprocess
import sys
import threading
import warnings

warnings.filterwarnings("ignore", category=DeprecationWarning)

# 1. subprocess.Popen must NOT invoke os.register_at_fork hooks.
hook_calls = []
os.register_at_fork(
    before=lambda: hook_calls.append("before"),
    after_in_parent=lambda: hook_calls.append("parent"),
    after_in_child=lambda: hook_calls.append("child"),
)
p = subprocess.Popen(
    [sys.executable, "-c", "pass"],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)
p.communicate()
assert p.returncode == 0
assert hook_calls == [], f"subprocess.Popen ran at_fork hooks: {hook_calls}"
print("popen_no_atfork_ok")

# 2. os.fork() while peer threads hammer collections.deque and Condition
# must never deadlock in threading._after_fork() or child deque operations.
stop = False
shared_dq = collections.deque()
cond = threading.Condition()


def deque_hammer():
    while not stop:
        shared_dq.append(1)
        shared_dq.appendleft(2)
        try:
            shared_dq.popleft()
            shared_dq.pop()
        except IndexError:
            pass
        with cond:
            cond.notify_all()


def waiter_hammer():
    while not stop:
        with cond:
            cond.wait(timeout=0.0005)


workers = [
    threading.Thread(target=deque_hammer),
    threading.Thread(target=deque_hammer),
    threading.Thread(target=waiter_hammer),
    threading.Thread(target=waiter_hammer),
]
for t in workers:
    t.start()

for _ in range(25):
    r_fd, w_fd = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(r_fd)
        shared_dq.clear()
        shared_dq.append(42)
        assert shared_dq.popleft() == 42
        os.write(w_fd, b"OK")
        os.close(w_fd)
        os._exit(0)
    os.close(w_fd)
    data = os.read(r_fd, 16)
    os.close(r_fd)
    _, status = os.waitpid(pid, 0)
    assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0
    assert data == b"OK"

stop = True
for t in workers:
    t.join()
print("fork_deque_ok")

# 3. Concurrent subprocess.Popen from multiple threads alongside gc.collect().
stop2 = False


def popen_worker():
    for _ in range(15):
        proc = subprocess.Popen(
            [sys.executable, "-c", "print(1)"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        out, err = proc.communicate()
        assert proc.returncode == 0
        assert out.strip() == b"1"


def gc_worker():
    while not stop2:
        _ = {str(i): [i, i + 1] for i in range(40)}
        gc.collect()


pthreads = [threading.Thread(target=popen_worker) for _ in range(4)]
gthread = threading.Thread(target=gc_worker, daemon=True)
gthread.start()
for t in pthreads:
    t.start()
for t in pthreads:
    t.join()
stop2 = True
print("mt_popen_gc_ok")

# 4. After Thread.join() returns and the caller drops its reference to the
# Thread object, any weakref held exclusively by that Thread must be dead
# before the referent is finalized (matching CPython _PyThreadState_Clear
# releasing sentinel locks only after dropping function/args/kwargs).
import weakref

fired = []


class Target:
    pass


class HolderThread(threading.Thread):
    def __init__(self, target):
        super().__init__()
        self.ref = weakref.ref(target, lambda _r: fired.append(1))

    def run(self):
        pass


for _ in range(50):
    obj = Target()
    thr = HolderThread(obj)
    thr.start()
    thr.join()
    thr = None
    obj = None

assert fired == [], f"weakref callback fired after Thread.join(): {len(fired)}"
print("thread_join_weakref_ok")
