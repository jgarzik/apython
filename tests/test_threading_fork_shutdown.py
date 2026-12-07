# Threading, fork, and shutdown conformance checks:
# 1. _thread.get_ident and _thread.get_native_id report __module__ == '_thread'.
# 2. os.fork() and os.forkpty() emit DeprecationWarning when multi-threaded
#    (and stay silent when single-threaded; -Werror clears and still returns pid).
# 3. _thread.start_new_thread() and os.fork() raise RuntimeError during
#    interpreter shutdown (__del__ finalizers).
# 4. threading.excepthook falls back to thread._stderr when sys.stderr is None.

import os
import subprocess
import sys
import _thread
import threading
import time
import warnings

# 1. __module__ of re-exported _thread builtins
print("modules:", _thread.get_ident.__module__, _thread.get_native_id.__module__)

# 2. Single-threaded os.fork() emits no DeprecationWarning
with warnings.catch_warnings(record=True) as ws:
    warnings.simplefilter("always", DeprecationWarning)
    pid = os.fork()
    if pid == 0:
        os._exit(0)
    wpid, wst = os.wait()
print("single_fork_warnings:", len(ws), wpid == pid, os.waitstatus_to_exitcode(wst))

# 3. Multi-threaded os.fork() and os.forkpty() emit DeprecationWarning in parent
ready = threading.Event()
stop = threading.Event()


def bg():
    ready.set()
    stop.wait(5)


t = threading.Thread(target=bg, daemon=True)
t.start()
ready.wait()

with warnings.catch_warnings(record=True) as ws:
    warnings.simplefilter("always", DeprecationWarning)
    pid = os.fork()
    if pid == 0:
        os._exit(0)
    os.waitpid(pid, 0)
msg = str(ws[0].message) if ws else ""
print("multi_fork:", len(ws), ws[0].category.__name__ if ws else None,
      f"(pid={os.getpid()})" in msg, "use of fork()" in msg)

with warnings.catch_warnings(record=True) as ws:
    warnings.simplefilter("always", DeprecationWarning)
    pid, fd = os.forkpty()
    if pid == 0:
        os._exit(0)
    os.close(fd)
    os.waitpid(pid, 0)
msg = str(ws[0].message) if ws else ""
print("multi_forkpty:", len(ws), ws[0].category.__name__ if ws else None,
      f"(pid={os.getpid()})" in msg, "use of forkpty()" in msg)

# With DeprecationWarning turned into error, fork still succeeds and returns pid
with warnings.catch_warnings(record=True):
    warnings.simplefilter("error", DeprecationWarning)
    pid = os.fork()
    if pid == 0:
        os._exit(0)
    _, st = os.waitpid(pid, 0)
print("multi_fork_werror:", pid > 0, os.waitstatus_to_exitcode(st))

stop.set()
t.join()

# 4. start_new_thread() and os.fork() during interpreter shutdown
code_thread = """
import _thread
def f():
    print("SHOULD_NOT_RUN")
class AtFin:
    def __del__(self):
        print("DEL_THREAD")
        _thread.start_new_thread(f, ())
x = AtFin()
"""
p = subprocess.run([sys.executable, "-c", code_thread],
                   capture_output=True, text=True)
print("shutdown_thread:", p.returncode, p.stdout.strip(),
      "can't create new thread at interpreter shutdown" in p.stderr)

code_fork = """
import os
class AtFin:
    def __del__(self):
        print("DEL_FORK")
        pid = os.fork()
        if pid == 0:
            os._exit(0)
x = AtFin()
"""
p = subprocess.run([sys.executable, "-c", code_fork],
                   capture_output=True, text=True)
print("shutdown_fork:", p.returncode, p.stdout.strip(),
      "can't fork at interpreter shutdown" in p.stderr)

# 5. Thread exception when sys.stderr is set to None after Thread creation
code_stderr = """
import sys, threading, time
running = False
def run():
    global running
    running = True
    while running:
        time.sleep(0.01)
    1 / 0
th = threading.Thread(target=run)
th.start()
while not running:
    time.sleep(0.01)
sys.stderr = None
running = False
th.join()
"""
p = subprocess.run([sys.executable, "-c", code_stderr],
                   capture_output=True, text=True)
print("stderr_none_1:", p.returncode, p.stdout,
      "Exception in thread" in p.stderr and "ZeroDivisionError" in p.stderr)

# And when sys.stderr is None BEFORE Thread creation, nothing is printed
code_stderr2 = """
import sys, threading
sys.stderr = None
def run():
    1 / 0
th = threading.Thread(target=run)
th.start()
th.join()
"""
p = subprocess.run([sys.executable, "-c", code_stderr2],
                   capture_output=True, text=True)
print("stderr_none_2:", p.returncode, p.stdout, p.stderr)
