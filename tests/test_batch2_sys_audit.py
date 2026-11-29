"""Differential test for Unlocker 5: PYTHONBREAKPOINT, sys.audit, sys attrs, BytesWarning."""

import gc
import mmap
import os
import socket
import subprocess
import sys
import tempfile
import warnings

PY = sys.executable


def run_py(*args, env=None):
    full_env = dict(os.environ)
    if env:
        for k, v in env.items():
            if v is None:
                full_env.pop(k, None)
            else:
                full_env[k] = v
    return subprocess.run([PY, *args], env=full_env, capture_output=True, text=True)


# 1. PYTHONBREAKPOINT
r = run_py("-c", "breakpoint(); print('bp0_ok')", env={"PYTHONBREAKPOINT": "0"})
assert r.returncode == 0 and r.stdout.strip() == "bp0_ok", (r.returncode, r.stdout, r.stderr)

with tempfile.TemporaryDirectory() as td:
    mod_path = os.path.join(td, "my_bp_hook.py")
    with open(mod_path, "w") as f:
        f.write("def hook(*a, **kw):\n    print('BP_CALLED', a, sorted(kw.items()))\n    return 99\n")
    r = run_py("-c", "res = breakpoint(1, 2, x=3); print('RES', res)",
               env={"PYTHONBREAKPOINT": "my_bp_hook.hook", "PYTHONPATH": td})
    assert r.returncode == 0, (r.returncode, r.stdout, r.stderr)
    assert r.stdout.splitlines() == ["BP_CALLED (1, 2) [('x', 3)]", "RES 99"], r.stdout

r = run_py("-c", "import warnings; warnings.simplefilter('always'); breakpoint(); print('bad_bp_ok')",
           env={"PYTHONBREAKPOINT": "no_such_module_xyz.hook"})
assert r.returncode == 0 and "bad_bp_ok" in r.stdout and "RuntimeWarning" in r.stderr, (r.returncode, r.stdout, r.stderr)
print("breakpoint_ok")

# 2. sys.stdlib_module_names
assert isinstance(sys.stdlib_module_names, frozenset)
for mod in ("os", "sys", "json", "asyncio", "typing", "io", "re", "posix"):
    assert mod in sys.stdlib_module_names, mod
assert "definitely_not_stdlib_xyz" not in sys.stdlib_module_names
print("stdlib_module_names_ok")

# 3. sys._current_exceptions
d0 = sys._current_exceptions()
assert isinstance(d0, dict) and len(d0) >= 1
assert all(v is None for v in d0.values())
try:
    raise ValueError("active_exc")
except ValueError as err:
    d1 = sys._current_exceptions()
    assert err in d1.values(), d1
print("current_exceptions_ok")

# 4. sys.exit arity
try:
    sys.exit(1, 2)
    raise AssertionError("expected TypeError")
except TypeError:
    pass
print("sys_exit_arity_ok")

# 5. sys.audit / sys.addaudithook (run in subprocess so global hooks don't leak)
audit_script = r"""
import gc, marshal, mmap, os, pickle, socket, sqlite3, sys, tempfile, _thread

seen = []
def hook(event, args):
    seen.append((event, args))

sys.addaudithook(hook)
sys.audit("custom.ev", 1, "a")
assert ("custom.ev", (1, "a")) in seen, seen

# Hook must not live in a Python list visible to gc.get_objects()
for o in gc.get_objects():
    if isinstance(o, list):
        assert hook not in o

# Marshal events
data = marshal.dumps((1, 2))
marshal.loads(data)
ev_names = [e for e, _ in seen]
assert "marshal.dumps" in ev_names and "marshal.loads" in ev_names

# gc events
gc.get_objects(generation=0)
gc.get_referents([1])
ev_names = [e for e, _ in seen]
assert "gc.get_objects" in ev_names and "gc.get_referents" in ev_names

# mmap, socket, sqlite3, sys._getframe
m = mmap.mmap(-1, 8)
m.close()
socket.gethostname()
con = sqlite3.connect(":memory:")
con.close()
sys._getframe()
ev_names = [e for e, _ in seen]
for expected in ("mmap.__new__", "socket.gethostname", "sqlite3.connect", "sys._getframe"):
    assert expected in ev_names, (expected, ev_names)

# object.__setattr__ on __name__, __bases__, __class__
class A: pass
class B: pass
class C(A): pass
a = A()
C.__name__ = "X"
C.__bases__ = (B,)
a.__class__ = B
sa = [(a_[0], a_[1]) for e, a_ in seen if e == "object.__setattr__"]
assert (C, "__name__") in sa and (C, "__bases__") in sa and (a, "__class__") in sa, sa

# open audit
with tempfile.NamedTemporaryFile() as tf:
    with open(tf.name, "rb") as f:
        pass
assert any(e == "open" for e, _ in seen)

# Blocking addaudithook: Exception swallowed, BaseException propagated
def blocker(event, args):
    if event == "sys.addaudithook":
        raise RuntimeError("no more")
sys.addaudithook(blocker)
extra = []
sys.addaudithook(lambda e, a: extra.append(e))
sys.audit("after.block")
assert extra == [], extra

print("audit_inner_ok")
"""
r = run_py("-c", audit_script)
assert r.returncode == 0 and r.stdout.strip() == "audit_inner_ok", (r.returncode, r.stdout, r.stderr)

# BaseException blocking addaudithook propagates
r = run_py("-c", """
import sys
def blocker(e, a):
    if e == 'sys.addaudithook':
        raise BaseException('stop')
sys.addaudithook(blocker)
try:
    sys.addaudithook(lambda e, a: None)
    raise AssertionError('did not propagate')
except BaseException as exc:
    assert type(exc) is BaseException and str(exc) == 'stop'
print('audit_baseexc_ok')
""")
assert r.returncode == 0 and r.stdout.strip() == "audit_baseexc_ok", (r.returncode, r.stdout, r.stderr)
print("audit_ok")

# 6. -b and -bb BytesWarning
r = run_py("-b", "-c", "import warnings; warnings.simplefilter('always'); s = str(b'abc'); _ = (b'a' == 'a'); print('b_ok')")
assert r.returncode == 0 and "b_ok" in r.stdout and "BytesWarning" in r.stderr, (r.returncode, r.stdout, r.stderr)

r = run_py("-bb", "-c", "str(b'abc')")
assert r.returncode != 0 and "BytesWarning" in r.stderr, (r.returncode, r.stdout, r.stderr)

r = run_py("-bb", "-c", "b'a' == 'a'")
assert r.returncode != 0 and "BytesWarning" in r.stderr, (r.returncode, r.stdout, r.stderr)

r = run_py("-bb", "-c", "b'a' != 'a'")
assert r.returncode != 0 and "BytesWarning" in r.stderr, (r.returncode, r.stdout, r.stderr)
print("bytes_warning_ok")
print("ALL_OK")
