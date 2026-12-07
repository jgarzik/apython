# Test _imp native lock (bdb skip + fork safety) and _warnings stacklevel=0.
import _imp
import bdb
import os
import sys
import threading
import time
import warnings

# 1. warnings.warn(..., stacklevel=0) must blame the caller, not _warnings.
def warn_at_zero():
    warnings.warn("zero-level-msg", DeprecationWarning, stacklevel=0)

with warnings.catch_warnings(record=True) as ws:
    warnings.simplefilter("always")
    warnings.filterwarnings("ignore", message="zero-level-msg", module=r"^__main__$")
    warn_at_zero()
print("stacklevel_0_filtered:", len(ws))

# 2. _imp.acquire_lock / release_lock / lock_held are built-in (no Python frames
# visible to bdb/settrace when stepping over imports).
seen_funcs = []
class StepCheck(bdb.Bdb):
    def user_call(self, frame, argument_list):
        seen_funcs.append(frame.f_code.co_name)
    def user_line(self, frame):
        self.set_step()

def lock_ops():
    _imp.acquire_lock()
    h1 = _imp.lock_held()
    _imp.release_lock()
    return h1

sc = StepCheck()
res = sc.runcall(lock_ops)
print("lock_held_true:", res, "imp_frames:", [f for f in seen_funcs if "lock" in f and f != "lock_ops"])

# 3. Nested _imp.acquire_lock() across os.fork() must preserve recursion depth in child.
for level in range(4):
    for _ in range(level):
        _imp.acquire_lock()
    pid = os.fork()
    if pid == 0:
        try:
            for _ in range(level):
                _imp.release_lock()
            os._exit(0 if not _imp.lock_held() else 2)
        except BaseException:
            os._exit(1)
    else:
        for _ in range(level):
            _imp.release_lock()
        _, status = os.waitpid(pid, 0)
        assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0, (level, status)
print("nested_fork_ok:", True)

# 4. os.fork() while a subthread holds the import lock must wait until release.
started = threading.Event()
mod_name = "_apy_test_fork_import_mod"
def importer():
    _imp.acquire_lock()
    sys.modules[mod_name] = "partial"
    started.set()
    time.sleep(0.02)
    sys.modules[mod_name] = "complete"
    _imp.release_lock()

t = threading.Thread(target=importer)
t.start()
started.wait()
with warnings.catch_warnings():
    warnings.simplefilter("ignore", DeprecationWarning)
    pid = os.fork()
if pid == 0:
    os._exit(0 if sys.modules.get(mod_name) == "complete" else 1)
else:
    t.join()
    _, status = os.waitpid(pid, 0)
    sys.modules.pop(mod_name, None)
    print("threaded_fork_ok:", os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0)
