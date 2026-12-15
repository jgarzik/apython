# Worker threads inherit the creating thread's signal mask (default empty set),
# rather than blocking all signals permanently, and os.fork() from a worker
# preserves the calling thread's signal mask.

import os
import signal
import threading
import time
import warnings

warnings.filterwarnings("ignore", category=DeprecationWarning)

# 1. Default worker inherits empty signal mask
mask_default = []


def check_default():
    mask_default.append(signal.pthread_sigmask(signal.SIG_BLOCK, []))


t = threading.Thread(target=check_default)
t.start()
t.join()
print("default worker mask empty:", len(mask_default[0]) == 0)

# 2. Worker inherits parent's blocked signal set
old = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGUSR1})
mask_inherited = []
try:
    def check_inherited():
        mask_inherited.append(signal.SIGUSR1 in signal.pthread_sigmask(signal.SIG_BLOCK, []))

    t2 = threading.Thread(target=check_inherited)
    t2.start()
    t2.join()
finally:
    signal.pthread_sigmask(signal.SIG_SETMASK, old)
print("inherited SIGUSR1:", mask_inherited[0])

# 3. Signal sent via pthread_kill to a worker runs Python handler on main thread
received = []
prev_handler = signal.signal(
    signal.SIGUSR2,
    lambda signum, frame: received.append((signum, threading.get_ident())),
)
try:
    ready = threading.Event()
    stop = threading.Event()
    worker_tid = [None]

    def wait_worker():
        worker_tid[0] = threading.get_ident()
        ready.set()
        stop.wait(5.0)

    t3 = threading.Thread(target=wait_worker)
    t3.start()
    ready.wait(5.0)
    signal.pthread_kill(worker_tid[0], signal.SIGUSR2)
    deadline = time.monotonic() + 2.0
    while not received and time.monotonic() < deadline:
        time.sleep(0.01)
    stop.set()
    t3.join()
finally:
    signal.signal(signal.SIGUSR2, prev_handler)

print("pthread_kill delivered on main:", len(received) == 1 and received[0] == (signal.SIGUSR2, threading.get_ident()))

# 4. Fork from worker preserves worker's signal mask
r_fd, w_fd = os.pipe()


def fork_worker():
    old_w = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGUSR1})
    try:
        pid = os.fork()
        if pid == 0:
            try:
                has_usr1 = signal.SIGUSR1 in signal.pthread_sigmask(signal.SIG_BLOCK, [])
                os.write(w_fd, b"1" if has_usr1 else b"0")
            finally:
                os._exit(0)
        else:
            os.waitpid(pid, 0)
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, old_w)


t4 = threading.Thread(target=fork_worker)
t4.start()
t4.join()
child_has_usr1 = os.read(r_fd, 1)
os.close(r_fd)
os.close(w_fd)
print("fork preserved SIGUSR1:", child_has_usr1 == b"1")
