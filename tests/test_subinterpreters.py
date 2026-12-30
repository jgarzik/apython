# Differential tests for _xxsubinterpreters and _xxinterpchannels.
import _xxsubinterpreters as xi
import _xxinterpchannels as xc
import os
import threading

main = xi.get_main()
print("main:", int(main), main == xi.get_current(), xi.is_running(main))

# Create, list, run, persist globals, destroy.
i1 = xi.create()
i2 = xi.create(isolated=False)
print("list:", [int(x) for x in xi.list_all()])
print("isolated_flag_check:", xi.is_running(i1), xi.is_running(i2))

# Shareability checks matching CPython 3.12.
for label, v in [
    ("none", None),
    ("int", 42),
    ("bigint", 2**100),
    ("bool", True),
    ("float", 1.5),
    ("str", "abc"),
    ("bytes", b"xyz"),
    ("tuple", (1, 2)),
    ("interpid", main),
]:
    print("shareable", label, xi.is_shareable(v))

# Persistent globals and shared dict copy semantics.
xi.run_string(i1, "x = 10; y = s", shared={"s": b"hello"})
cid = xc.create()
xi.run_string(
    i1,
    "import _xxinterpchannels as c; c.send(ch, x + 5); c.send(ch, y)",
    shared={"ch": cid.send},
)
print("recv1:", xc.recv(cid))
got_bytes = xc.recv(cid)
print("recv2:", got_bytes, type(got_bytes).__name__)

# Non-blocking recv on empty channel + default.
try:
    xc.recv(cid)
except xc.ChannelEmptyError as e:
    print("empty:", str(e))
sentinel = object()
print("default_ok:", xc.recv(cid, sentinel) is sentinel)

# Copy-on-transfer identity check.
orig = b"spam"
xc.send(cid, orig)
copied = xc.recv(cid)
print("copy_distinct:", copied == orig, copied is not orig)

# Isolated vs non-isolated restrictions (fork, exec, daemon thread).
for label, interp in [("iso", i1), ("noniso", i2)]:
    try:
        xi.run_string(
            interp,
            "import threading\n"
            "t = threading.Thread(target=lambda: None, daemon=True)\n"
            "t.start(); t.join()\n",
        )
        print(label, "daemon: ok")
    except xi.RunFailedError as e:
        print(label, "daemon:", str(e).split(":")[0])

try:
    xi.run_string(i1, "import os; os.fork()")
except xi.RunFailedError as e:
    print("iso fork:", str(e).split(":")[0])

try:
    xi.run_string(i1, "import os, sys; os.execl(sys.executable)")
except xi.RunFailedError as e:
    print("iso exec:", str(e).split(":")[0])

# RunFailedError formatting.
try:
    xi.run_string(i1, 'raise ValueError("boom")')
except xi.RunFailedError as e:
    print("run_failed:", str(e))

# Concurrent subinterpreters exchanging data over a channel.
ch2 = xc.create()
def worker():
    xi.run_string(
        i2,
        "import _xxinterpchannels as c\n"
        "for k in range(5):\n"
        "    c.send(ch, k * k)\n",
        shared={"ch": ch2.send},
    )

t = threading.Thread(target=worker)
t.start()
t.join()
vals = []
while True:
    v = xc.recv(ch2, None)
    if v is None:
        break
    vals.append(v)
print("concurrent:", vals)

# Close send end while non-empty, drain remaining items, then closed.
ch3 = xc.create()
xc.send(ch3, b"one")
xc.send(ch3, b"two")
xc.close(ch3, send=True)
try:
    xc.send(ch3, b"three")
except xc.ChannelClosedError:
    print("send_after_close: closed")
print("drain:", xc.recv(ch3), xc.recv(ch3))
try:
    xc.recv(ch3)
except xc.ChannelClosedError:
    print("recv_after_drain: closed")

# Destroying sending interpreter drops its queued items and closes channel.
ch4 = xc.create()
i3 = xi.create()
xi.run_string(
    i3,
    "import _xxinterpchannels as c; c.send(ch, b'dropme')",
    shared={"ch": ch4.send},
)
print("before_destroy_senders:", [int(x) for x in xc.list_interpreters(ch4, send=True)])
xi.destroy(i3)
try:
    xc.recv(ch4)
except xc.ChannelClosedError:
    print("after_destroy_sender: closed")

# Clean up remaining interpreters and channels.
xc.destroy(cid)
xc.destroy(ch2)
xc.destroy(ch3)
xc.destroy(ch4)
xi.destroy(i1)
xi.destroy(i2)
print("final_list:", [int(x) for x in xi.list_all()])

# --- External review regression coverage (#1, #3, #5-#17, #19) ---
import _imp
import atexit
import builtins
import codecs
import copyreg
import io
import pickle
import posix
import sys
import time

# #1: exception whose __str__ raises must not segfault (CPython 3.12 prints
# an unraisable message to stderr on this case, so keep output clean here).
if sys.implementation.name == "apython":
    i_r1 = xi.create()
    try:
        xi.run_string(
            i_r1,
            "class E(Exception):\n    def __str__(self): return 1/0\nraise E()",
        )
        raise AssertionError("expected RunFailedError")
    except xi.RunFailedError:
        pass
    xi.destroy(i_r1)
print("r1_handled: ok")

# #3: late teardown warning (ContextVar + threading.local open file) must not crash
i_r3 = xi.create()
xi.run_string(
    i_r3,
    "import warnings, contextvars, threading\n"
    "warnings.simplefilter('ignore')\n"
    "cv = contextvars.ContextVar('f')\n"
    "cv.set(open('/dev/null'))\n"
    "tl = threading.local()\n"
    "tl.f = open('/dev/null')\n",
)
xi.destroy(i_r3)
print("r3_teardown: ok")

# #5: create() while holding import lock must not deadlock
_imp.acquire_lock()
try:
    i_r5 = xi.create()
    xi.run_string(i_r5, "import json, decimal; assert decimal.Decimal('1.5') == 1.5")
    xi.destroy(i_r5)
finally:
    _imp.release_lock()
print("r5_implock: ok")

# #6: destroy must not run or remove main's atexit callbacks
_r6_ran = []
atexit.register(_r6_ran.append, "main")
i_r6 = xi.create()
xi.run_string(i_r6, "import atexit; atexit.register(lambda: None)")
xi.destroy(i_r6)
print("r6_atexit:", _r6_ran, atexit._ncallbacks() >= 1)
atexit.unregister(_r6_ran.append)

# #7: pickle in subinterpreter must not break main's copyreg registrations
i_r7 = xi.create()
xi.run_string(i_r7, "import pickle; assert pickle.loads(pickle.dumps([1, 2])) == [1, 2]")
xi.destroy(i_r7)
class _R7Class:
    pass
copyreg.pickle(_R7Class, lambda c: (int, (7,)))
print("r7_pickle:", pickle.loads(pickle.dumps(_R7Class())))

# #8: native modules isolated between interpreters
i_r8 = xi.create()
xi.run_string(i_r8, "import posix, time; posix.poison = 1; time.time = lambda: 0")
xi.destroy(i_r8)
print("r8_native:", hasattr(posix, "poison"), time.time() > 0)

# #9: class bodies and exec use subinterpreter's builtins
builtins._r9_main = 999
i_r9 = xi.create()
xi.run_string(
    i_r9,
    "import builtins\n"
    "builtins._r9_sub = 123\n"
    "class C:\n    v = _r9_sub\n"
    "assert C.v == 123\n"
    "ns = {}\n"
    "exec('x = _r9_sub', ns)\n"
    "assert ns['x'] == 123\n"
    "try:\n    class D:\n        w = _r9_main\n    assert False\n"
    "except NameError:\n    pass\n"
    "try:\n    exec('y = _r9_main', {})\n    assert False\n"
    "except NameError:\n    pass\n",
)
xi.destroy(i_r9)
del builtins._r9_main
print("r9_builtins: ok")

# #10: new interpreter does not inherit main's live sys/builtins mutations
_r10_buf = io.StringIO()
_r10_old_out = sys.stdout
sys.stdout = _r10_buf
sys._r10_leak = 1
builtins._r10_leak = 2
try:
    i_r10 = xi.create()
    xi.run_string(
        i_r10,
        "import sys, builtins\n"
        "assert not hasattr(sys, '_r10_leak')\n"
        "assert not hasattr(builtins, '_r10_leak')\n",
    )
    xi.destroy(i_r10)
finally:
    sys.stdout = _r10_old_out
    del sys._r10_leak
    del builtins._r10_leak
print("r10_snapshot:", repr(_r10_buf.getvalue()))

# #11: recursion limit, int_max_str_digits, and __subclasses__ isolated
i_r11 = xi.create()
xi.run_string(
    i_r11,
    "import sys\n"
    "sys.setrecursionlimit(777)\n"
    "sys.set_int_max_str_digits(5000)\n"
    "class _R11SubOnly:\n    pass\n"
    "assert sys.getrecursionlimit() == 777\n"
    "assert sys.get_int_max_str_digits() == 5000\n"
    "assert any(c.__name__ == '_R11SubOnly' for c in object.__subclasses__())\n",
)
print(
    "r11_limits:",
    sys.getrecursionlimit(),
    sys.get_int_max_str_digits(),
    any(c.__name__ == "_R11SubOnly" for c in object.__subclasses__()),
)
xi.destroy(i_r11)

# #12: channel queued inside another channel survives sender dropping temp ChannelID
_r12_outer = xc.create()
xc.send(_r12_outer, xc.create())
_r12_inner = xc.recv(_r12_outer)
print("r12_transit:", isinstance(_r12_inner, xc.ChannelID))
xc.destroy(_r12_inner)
xc.destroy(_r12_outer)

# #13: cyclic garbage finalized during destroy while module globals remain live
_r13_r, _r13_w = os.pipe()
i_r13 = xi.create()
xi.run_string(
    i_r13,
    f"import os\nclass C:\n    def __del__(self):\n        os.write({_r13_w}, b'Z')\n"
    "a = C()\na.me = a\n",
)
xi.destroy(i_r13)
os.close(_r13_w)
_r13_data = os.read(_r13_r, 10)
os.close(_r13_r)
print("r13_cyclic_gc:", _r13_data)

# #14: dropping InterpreterID automatically ends created interpreter
for _ in range(5):
    xi.create()
print("r14_auto_destroy:", len(xi.list_all()))

# #16: create() succeeds even when main clears sys.path
_r16_saved = list(sys.path)
sys.path.clear()
try:
    i_r16 = xi.create()
    xi.run_string(i_r16, "import sys, json; assert len(sys.path) > 0")
    xi.destroy(i_r16)
finally:
    sys.path[:] = _r16_saved
print("r16_syspath: ok")

# #17: forkpty and preexec_fn rejected in both isolated and non-isolated subinterpreters
for _iso in (True, False):
    i_r17 = xi.create(isolated=_iso)
    for _lbl, _code in [
        ("forkpty", "import os; os.forkpty()"),
        ("preexec", "import subprocess; subprocess.run(['true'], preexec_fn=lambda: None)"),
    ]:
        try:
            xi.run_string(i_r17, _code)
            print("r17", _iso, _lbl, "UNEXPECTED_OK")
        except xi.RunFailedError as e:
            print("r17", _iso, _lbl, str(e).split(":", 1)[1].strip())
    xi.destroy(i_r17)

# #19: run_string accepts str subclasses
class _R19Str(str):
    pass
i_r19 = xi.create()
xi.run_string(i_r19, _R19Str("val = 99"))
xi.run_string(i_r19, _R19Str("assert val == 99"))
xi.destroy(i_r19)
print("r19_str_sub: ok")

# Audited codec & TypeAliasType isolation
i_aud = xi.create()
xi.run_string(
    i_aud,
    "import codecs\n"
    "type _SubAliasA = int\n"
    "type _SubAliasB = str\n"
    "assert (_SubAliasA | _SubAliasB) is not None\n"
    "def _s(n):\n    if n == 'sub_only_enc': return codecs.lookup('utf-8')\n"
    "codecs.register(_s)\n"
    "assert 'ok'.encode('sub_only_enc') == b'ok'\n",
)
xi.destroy(i_aud)
try:
    "ok".encode("sub_only_enc")
    print("aud_codec: LEAKED")
except LookupError:
    print("aud_codec: isolated")
