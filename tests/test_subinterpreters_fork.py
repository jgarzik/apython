# Differential tests for subinterpreter fork, at_fork, thread-destroy, and
# shutdown-creation safety (#2, #4, #11 register_at_fork, #18).
import _xxsubinterpreters as xi
import os
import sys
import time

# #11: subinterpreter os.register_at_fork hooks must not run on main's os.fork()
# or persist after destroy().
i_af = xi.create()
xi.run_string(
    i_af,
    "import os\n"
    "os.register_at_fork(before=lambda: (_ for _ in ()).throw(RuntimeError('leaked')))\n",
)
xi.destroy(i_af)
pid = os.fork()
if pid == 0:
    os._exit(0)
_, st = os.waitpid(pid, 0)
print("r11_atfork:", os.WIFEXITED(st), os.WEXITSTATUS(st))
sys.stdout.flush()

# #2 & #18: apython-specific safety guarantees (CPython aborts on #2 and hangs on #18).
if sys.implementation.name == "apython":
    import warnings
    # #2: destroy with live _thread refuses cleanly instead of UAF segfault
    i2 = xi.create(isolated=False)
    xi.run_string(
        i2,
        "import _thread, time\n"
        "stop = False\n"
        "def f():\n"
        "    import json, sys\n"
        "    while not stop:\n"
        "        time.sleep(0.005)\n"
        "_thread.start_new_thread(f, ())\n"
        "time.sleep(0.02)\n",
    )
    try:
        xi.destroy(i2)
        raise AssertionError("destroy should refuse live thread")
    except RuntimeError:
        pass
    xi.run_string(i2, "stop = True")
    time.sleep(0.04)
    xi.destroy(i2)

    # #18: forked child with active subinterpreter exits cleanly via sys.exit(0)
    i18 = xi.create()
    with warnings.catch_warnings():
        warnings.simplefilter("ignore", DeprecationWarning)
        pid = os.fork()
    if pid == 0:
        sys.exit(0)
    _, st = os.waitpid(pid, 0)
    assert os.WIFEXITED(st) and os.WEXITSTATUS(st) == 0, st
    xi.destroy(i18)

# #4: create() inside a cyclic __del__ during process shutdown raises RuntimeError
# instead of hanging forever.
class _R4Shutdown:
    def __del__(self):
        try:
            xi.create()
        except RuntimeError:
            print("r4_shutdown: RuntimeError")

_r4 = _R4Shutdown()
_r4.me = _r4
del _r4
