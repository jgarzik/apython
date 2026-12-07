import bdb
import os
import sys
import tempfile
import threading

# 1. sys._stdlib_dir is canonicalized (no unresolved symlink components)
assert sys._stdlib_dir == os.path.realpath(sys._stdlib_dir), sys._stdlib_dir

# 2. sys.settrace does not trace into internal _thread / _io / _imp frames
seen = []
def tracer(frame, event, arg):
    if event == "call":
        seen.append(frame.f_code.co_filename)
    return tracer

def work():
    lk = threading.RLock()
    with lk:
        pass
    with open(__file__, "rb") as f:
        f.read(8)

sys.settrace(tracer)
try:
    work()
finally:
    sys.settrace(None)

for fn in seen:
    base = os.path.basename(fn)
    assert base not in ("_thread.py", "_io.py", "_imp.py"), f"leaked frame: {fn}"

# 3. bdb stepping over an import skips internal lock/io/import frames
events = []
class StepBdb(bdb.Bdb):
    def user_line(self, frame):
        events.append(("line", frame.f_code.co_name))
        if len(events) >= 2:
            self.set_quit()
        else:
            self.set_step()
    def user_call(self, frame, args):
        events.append(("call", frame.f_code.co_name))
        self.set_quit()

with tempfile.TemporaryDirectory() as td:
    mod_name = "_apy_bdb_step_tmp"
    with open(os.path.join(td, mod_name + ".py"), "w") as f:
        f.write("X = 1\n")
    saved_meta = list(sys.meta_path)
    sys.meta_path[:] = [
        m for m in sys.meta_path if m.__module__.startswith("_frozen_importlib")
    ]
    sys.path.insert(0, td)
    try:
        def do_import():
            __import__(mod_name)
            return 42
        dbg = StepBdb(skip=("importlib*", "zipimport", "encodings.*", mod_name))
        dbg.runcall(do_import)
    finally:
        sys.meta_path[:] = saved_meta
        sys.path.remove(td)
        sys.modules.pop(mod_name, None)

assert events == [("line", "do_import"), ("line", "do_import")], events

print("OK")
