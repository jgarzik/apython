"""Differential regression tests for all 11 external code review findings on PR #56."""

import gc
import io
import marshal
import os
import socket
import sqlite3
import struct
import subprocess
import sys
import tempfile
import threading
import weakref

# ---------------------------------------------------------------------------
# 1. P1: Weak-reference proxy fallback protocols (contains, getitem, setitem, delitem)
# ---------------------------------------------------------------------------
class IterOnly:
    def __init__(self, items):
        self._items = list(items)
    def __iter__(self):
        return iter(self._items)

class CustomContains:
    def __init__(self, items):
        self._items = set(items)
    def __contains__(self, x):
        return x in self._items

class CustomMapping:
    def __init__(self):
        self._d = {}
    def __getitem__(self, k):
        return self._d[k]
    def __setitem__(self, k, v):
        self._d[k] = v
    def __delitem__(self, k):
        del self._d[k]

io_obj = IterOnly([10, 20, 30])
io_proxy = weakref.proxy(io_obj)
assert 20 in io_proxy
assert 99 not in io_proxy

cc_obj = CustomContains(["a", "b"])
cc_proxy = weakref.proxy(cc_obj)
assert "a" in cc_proxy
assert "z" not in cc_proxy

cm_obj = CustomMapping()
cm_proxy = weakref.proxy(cm_obj)
cm_proxy[0] = "zero"
cm_proxy["k"] = 42
assert cm_proxy[0] == "zero"
assert cm_proxy["k"] == 42
del cm_proxy[0]
try:
    _ = cm_proxy[0]
    assert False
except KeyError:
    pass
print("proxy_ok")

# ---------------------------------------------------------------------------
# 2. P1: __bases__ reassignment updates descendant MROs, __subclasses__, slots,
#        and rejects indirect cycles and incompatible native/slotted layouts
# ---------------------------------------------------------------------------
class BaseA:
    def who(self):
        return "A"

class BaseB:
    def who(self):
        return "B"
    def __len__(self):
        return 77

class MidC(BaseA):
    pass

class LeafD(MidC):
    pass

assert LeafD().who() == "A"
assert BaseA in LeafD.__mro__
assert MidC in BaseA.__subclasses__()

MidC.__bases__ = (BaseB,)
assert MidC().who() == "B"
assert LeafD().who() == "B"
assert BaseB in LeafD.__mro__
assert BaseA not in LeafD.__mro__
assert len(MidC()) == 77
assert len(LeafD()) == 77
assert MidC in BaseB.__subclasses__()
assert MidC not in BaseA.__subclasses__()

# Indirect inheritance cycle must fail with TypeError
try:
    BaseB.__bases__ = (LeafD,)
    assert False
except TypeError:
    pass

# Incompatible native / slotted layouts must fail with TypeError
class SlottedBase:
    __slots__ = ("slot_x",)

try:
    MidC.__bases__ = (SlottedBase,)
    assert False
except TypeError:
    pass

try:
    MidC.__bases__ = (int,)
    assert False
except TypeError:
    pass

# Rollback on inconsistent MRO in descendant
class M1:
    pass
class M2:
    pass
class MSub(M1, M2):
    pass
try:
    # M2.__bases__ = (M1,) would make MSub(M1, M2) have inconsistent MRO (M1 before M2, M2->M1)
    M2.__bases__ = (M1,)
    assert False
except TypeError:
    pass
assert M2.__bases__ == (object,)
assert MSub.__mro__ == (MSub, M1, M2, object)
print("bases_ok")

# ---------------------------------------------------------------------------
# 3. P1: sys._current_exceptions() concurrent thread safety
# ---------------------------------------------------------------------------
_ce_stop = threading.Event()
_ce_ready = threading.Event()

def _ce_worker():
    try:
        raise ValueError("worker_exc")
    except ValueError:
        _ce_ready.set()
        while not _ce_stop.is_set():
            pass

_t = threading.Thread(target=_ce_worker)
_t.start()
_ce_ready.wait(timeout=5)
snap = sys._current_exceptions()
assert isinstance(snap, dict)
assert _t.ident in snap
assert isinstance(snap[_t.ident], ValueError)
_ce_stop.set()
_t.join()
print("current_exc_ok")

# ---------------------------------------------------------------------------
# 4. P1: compile() audit hook must not inherit outer optimize= or clobber future flags
# ---------------------------------------------------------------------------
sub_compile_code = r"""
import __future__, sys

inner_assert_raised = False
def hook(ev, args):
    global inner_assert_raised
    if ev == "compile":
        src, fn = args
        assert isinstance(src, bytes), f"expected bytes, got {type(src)}"
        if fn == "<outer_opt>":
            try:
                exec("assert False", {})
            except AssertionError:
                inner_assert_raised = True
        elif fn == "<outer_fut>":
            compile("x = 1", "<inner_plain>", "exec")

sys.addaudithook(hook)
compile("assert False", "<outer_opt>", "exec", optimize=1)
assert inner_assert_raised, "inner exec inherited outer optimize=1"

c = compile("def f(x: int) -> str: pass", "<outer_fut>", "exec",
            flags=__future__.annotations.compiler_flag, dont_inherit=True)
ns = {}
exec(c, ns)
assert ns["f"].__annotations__ == {"x": "int", "return": "str"}, ns["f"].__annotations__
print("sub_compile_ok")
"""
r = subprocess.run([sys.executable, "-c", sub_compile_code], capture_output=True, text=True)
assert r.returncode == 0 and "sub_compile_ok" in r.stdout, (r.returncode, r.stdout, r.stderr)
print("compile_audit_ok")

# ---------------------------------------------------------------------------
# 5. P1+P2: sys.excepthook audit RuntimeError suppresses, ValueError unraisable + hook runs,
#           borrowed traceback across audit callback, missing hook still emits with None
# ---------------------------------------------------------------------------
# 5a. RuntimeError veto suppresses reporting completely
sub_eh_rt = r"""
import sys
hook_called = False
def my_hook(t, v, tb):
    global hook_called
    hook_called = True
    print("MY_HOOK_CALLED")
sys.excepthook = my_hook
def audit(ev, args):
    if ev == "sys.excepthook":
        raise RuntimeError("veto")
sys.addaudithook(audit)
raise KeyError("orig")
"""
r = subprocess.run([sys.executable, "-c", sub_eh_rt], capture_output=True, text=True)
assert r.returncode != 0
assert "MY_HOOK_CALLED" not in r.stdout
assert "KeyError" not in r.stderr
assert "RuntimeError" not in r.stderr

# 5b. ValueError in audit prints unraisable AND still invokes configured sys.excepthook
#     AND mutating exc.__traceback__ inside audit doesn't crash or corrupt tb passed to hook
sub_eh_val = r"""
import sys
def my_hook(t, v, tb):
    print("HOOK_GOT", t.__name__, str(v), tb is not None)
sys.excepthook = my_hook
def audit(ev, args):
    if ev == "sys.excepthook":
        hook, typ, val, tb = args
        val.__traceback__ = None
        raise ValueError("audit_err")
sys.addaudithook(audit)
raise KeyError("orig2")
"""
r = subprocess.run([sys.executable, "-c", sub_eh_val], capture_output=True, text=True)
assert r.returncode != 0
assert "HOOK_GOT KeyError 'orig2' True" in r.stdout, (r.stdout, r.stderr)
assert "ValueError: audit_err" in r.stderr, (r.stdout, r.stderr)

# 5c. Missing sys.excepthook still audits with hook=None
sub_eh_missing = r"""
import sys
del sys.excepthook
def audit(ev, args):
    if ev == "sys.excepthook":
        print("MISSING_AUDIT", args[0] is None, args[1].__name__)
sys.addaudithook(audit)
raise KeyError("orig3")
"""
r = subprocess.run([sys.executable, "-c", sub_eh_missing], capture_output=True, text=True)
assert r.returncode != 0
assert "MISSING_AUDIT True KeyError" in r.stdout, (r.stdout, r.stderr)
print("excepthook_audit_ok")

# ---------------------------------------------------------------------------
# 6. P2: f_lineno jump across nested try inside same except block + reject opcode jump
# ---------------------------------------------------------------------------
def jump_within_except():
    log = []
    try:
        raise ValueError("boom")
    except ValueError:
        log.append("start")     # +5 -> jump to +10
        try:                    # +6
            log.append("skip1") # +7
        except KeyError:        # +8
            pass                # +9
        log.append("end")       # +10
    return log

base = jump_within_except.__code__.co_firstlineno
jumped = [False]
def _tr_within(frame, event, arg):
    if frame.f_code is jump_within_except.__code__:
        if event == "line" and not jumped[0] and frame.f_lineno == base + 5:
            jumped[0] = True
            frame.f_lineno = base + 10
        return _tr_within
    return None

sys.settrace(_tr_within)
try:
    res = jump_within_except()
finally:
    sys.settrace(None)
assert res == ["end"], res

# Jumping from an 'opcode' event must fail with ValueError.  The events begin
# with the first settrace() after a frame has asked, so this traces twice.
def _op_target():
    x = 1
    y = 2
    return x + y

_op_base = _op_target.__code__.co_firstlineno
_op_err = [None]
def _tr_op(frame, event, arg):
    if frame.f_code is _op_target.__code__:
        frame.f_trace_opcodes = True
        if event == "opcode" and _op_err[0] is None:
            try:
                frame.f_lineno = _op_base + 2
                _op_err[0] = "NO_ERROR"
            except ValueError as e:
                _op_err[0] = e
        return _tr_op
    return None

for _ in range(2):
    sys.settrace(_tr_op)
    try:
        _op_target()
    finally:
        sys.settrace(None)
assert isinstance(_op_err[0], ValueError), _op_err[0]
print("flineno_ok")

# ---------------------------------------------------------------------------
# 7. P2: struct.iter_unpack retains live mutable buffer export until StopIteration
# ---------------------------------------------------------------------------
ba = bytearray(b"\x01\x02\x03\x04")
it = struct.iter_unpack("B", ba)
assert next(it) == (1,)
ba[1] = 99
assert next(it) == (99,)
try:
    ba.append(5)
    assert False, "expected BufferError while iter_unpack active"
except BufferError:
    pass
assert next(it) == (3,)
assert next(it) == (4,)
try:
    ba.append(5)
    assert False, "expected BufferError before StopIteration"
except BufferError:
    pass
try:
    next(it)
    assert False
except StopIteration:
    pass
ba.append(5)
assert len(ba) == 5
print("iter_unpack_ok")

# ---------------------------------------------------------------------------
# 8. P2: SQLite handle audit failure closes handle without leaking descriptors
# ---------------------------------------------------------------------------
sub_sqlite_leak = r"""
import gc, os, sqlite3, sys, tempfile

def count_fds():
    return len(os.listdir("/proc/self/fd"))

def audit(ev, args):
    if ev == "sqlite3.connect/handle":
        raise RuntimeError("deny_handle")

sys.addaudithook(audit)
with tempfile.NamedTemporaryFile(suffix=".db") as tf:
    gc.collect()
    before = count_fds()
    for _ in range(5):
        try:
            sqlite3.connect(tf.name)
            assert False
        except RuntimeError:
            pass
    gc.collect()
    after = count_fds()
    assert after == before, f"fd leak: before={before} after={after}"
print("sqlite_noleak_ok")
"""
r = subprocess.run([sys.executable, "-c", sub_sqlite_leak], capture_output=True, text=True)
assert r.returncode == 0 and "sqlite_noleak_ok" in r.stdout, (r.returncode, r.stdout, r.stderr)
print("sqlite_audit_ok")

# ---------------------------------------------------------------------------
# 9. P2: Audit event payloads & entry points (open/FileIO, marshal.dumps,
#        gc.get_objects, socket(fileno=...), builtins.breakpoint)
# ---------------------------------------------------------------------------
sub_payloads = r"""
import gc, io, marshal, os, socket, sys

seen = []
def audit(ev, args):
    if ev in ("open", "marshal.dumps", "gc.get_objects", "socket.__new__", "builtins.breakpoint"):
        seen.append((ev, args))

sys.addaudithook(audit)

# open + direct FileIO both emit with non-zero OS flags (O_CLOEXEC on Linux)
f1 = io.FileIO(os.devnull, "rb")
f1.close()
f2 = open(os.devnull, "rb")
f2.close()
open_evs = [a for ev, a in seen if ev == "open"]
assert len(open_evs) == 2, open_evs
assert open_evs[0][0] == os.devnull and open_evs[0][1] == "rb" and open_evs[0][2] != 0, open_evs[0]
assert open_evs[1][0] == os.devnull and open_evs[1][2] != 0, open_evs[1]

# marshal.dumps reports explicit version
marshal.dumps(1, 1)
marshal.dumps(1, 2)
marshal.dumps(1)
m_evs = [a for ev, a in seen if ev == "marshal.dumps"]
assert m_evs == [(1, 1), (1, 2), (1, 4)], m_evs

# gc.get_objects reports -1 by default and generation int when given
gc.get_objects()
gc.get_objects(0)
g_evs = [a for ev, a in seen if ev == "gc.get_objects"]
assert g_evs == [(-1,), (0,)], g_evs

# socket(fileno=...) emits socket.__new__
s1 = socket.socket()
s2 = socket.socket(fileno=os.dup(s1.fileno()))
s1.close(); s2.close()
sock_evs = [a for ev, a in seen if ev == "socket.__new__"]
assert len(sock_evs) == 2, sock_evs
assert sock_evs[1][1:] == (-1, -1, -1), sock_evs[1]

# breakpoint() emits builtins.breakpoint with hook
called = []
def _bp(*a, **kw):
    called.append((a, kw))
sys.breakpointhook = _bp
breakpoint(1, x=2)
assert called == [((1,), {"x": 2})], called
bp_evs = [a for ev, a in seen if ev == "builtins.breakpoint"]
assert bp_evs == [(_bp,)], bp_evs
print("payloads_ok")
"""
r = subprocess.run([sys.executable, "-c", sub_payloads], capture_output=True, text=True)
assert r.returncode == 0 and "payloads_ok" in r.stdout, (r.returncode, r.stdout, r.stderr)
print("audit_payloads_ok")
print("ALL_OK")
