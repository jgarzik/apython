import atexit
import contextvars
import subprocess
import sys
import _thread

# 1. contextvars: ContextVar/Context/Token strictness, equality, cross-context reset
cv = contextvars.ContextVar("cv", default=1)
ctx1 = contextvars.Context()
ctx2 = contextvars.Context()
tok = ctx1.run(cv.set, 99)
try:
    cv.reset(tok)
    print("ctx reset diff: NO ERROR")
except ValueError as e:
    print("ctx reset diff:", "different Context" in str(e))

def _f():
    cv.set("spam")
    return contextvars.copy_context()

ret = ctx2.run(_f)
print("ctx eq:", ctx2 == ret, ctx1 == ctx2, ctx1 == {})

for cls in (contextvars.ContextVar, contextvars.Context, contextvars.Token):
    try:
        type("Sub", (cls,), {})
        print("ctx sub:", cls.__name__, "ALLOWED")
    except TypeError as e:
        print("ctx sub:", cls.__name__, "not an acceptable base type" in str(e))

for args, kw in [((1,), {}), ((1,), {"a": 1}), ((), {"a": 1})]:
    try:
        contextvars.Context(*args, **kw)
        print("ctx ctor:", "NO ERROR")
    except TypeError as e:
        print("ctx ctor:", "any arguments" in str(e))
print("ctx ctor empty kw:", isinstance(contextvars.Context(**{}), contextvars.Context))

try:
    contextvars.ContextVar()
except TypeError as e:
    print("cv ctor 0:", "takes exactly 1" in str(e))

# 2. _thread unraisable exception routes through sys.unraisablehook + audit
unraisable_events = []
audit_events = []
orig_hook = sys.unraisablehook
def _my_hook(args):
    unraisable_events.append((args.exc_type.__name__, str(args.exc_value), args.err_msg, args.object))

def _audit(ev, args):
    if ev == "sys.unraisablehook":
        audit_events.append((args[0] is _my_hook, args[1].exc_type.__name__, str(args[1].exc_value)))

sys.addaudithook(_audit)
sys.unraisablehook = _my_hook

done = _thread.allocate_lock()
done.acquire()
def _boom():
    try:
        raise ValueError("thread boom")
    finally:
        done.release()
_thread.start_new_thread(_boom, ())
done.acquire()
# Wait briefly via another lock or spin? Wait: release happened in finally BEFORE _bootstrap catches it!
# So do a tiny sleep to let _bootstrap invoke sys.unraisablehook.
import time
for _ in range(200):
    if unraisable_events:
        break
    time.sleep(0.005)
print("thread unraisable:", len(unraisable_events), unraisable_events[0][:2] if unraisable_events else None)
print("thread audit:", audit_events[0] if audit_events else None)

# 3. atexit unraisablehook (including SystemExit) and del sys.modules['atexit']
unraisable_events.clear()
audit_events.clear()
def _ax_err():
    raise KeyError("ax boom")
def _ax_exit():
    sys.exit(7)
atexit.register(_ax_err)
atexit.register(_ax_exit)
atexit._run_exitfuncs()
print("atexit unraisable:", [(e[0], e[1]) for e in unraisable_events])
print("atexit audit count:", len(audit_events))
sys.unraisablehook = orig_hook

code = """
import sys
import atexit as a1
del sys.modules['atexit']
import atexit as a2
del sys.modules['atexit']
assert a1 is not a2
a1.register(print, 'atexit1')
a2.register(print, 'atexit2')
"""
res = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True)
print("atexit multi:", res.returncode, res.stdout.splitlines(), res.stderr)

# 4. sys.setprofile generator events (no spurious 'return' on generator creation)
def _gen():
    yield 1
    yield 2

def _driver():
    g = _gen()
    for _ in g:
        pass

prof_events = []
def _prof(frame, event, arg):
    if event in ("call", "return") and frame.f_code.co_name in ("_gen", "_driver"):
        prof_events.append((event, frame.f_code.co_name))

sys.setprofile(_prof)
_driver()
sys.setprofile(None)
print("profile gen events:", prof_events)
