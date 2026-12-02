"""Differential test suite for PEP 669 sys.monitoring."""

import sys
import threading
import types

m = sys.monitoring
E = m.events

T0 = 2
T1 = 3
T2 = 4


def cleanup_tools():
    for tid in range(6):
        if m.get_tool(tid) is not None:
            m.set_events(tid, 0)
            m.free_tool_id(tid)
        for bit in range(17):
            m.register_callback(tid, 1 << bit, None)
    m.restart_events()


# 1. Module surface and constants
assert m.__name__ == "sys.monitoring"
assert "sys.monitoring" not in sys.modules
assert m.DEBUGGER_ID == 0
assert m.COVERAGE_ID == 1
assert m.PROFILER_ID == 2
assert m.OPTIMIZER_ID == 5
assert E.NO_EVENTS == 0
assert E.PY_START == 1
assert E.PY_RESUME == 2
assert E.PY_RETURN == 4
assert E.PY_YIELD == 8
assert E.CALL == 16
assert E.LINE == 32
assert E.INSTRUCTION == 64
assert E.JUMP == 128
assert E.BRANCH == 256
assert E.STOP_ITERATION == 512
assert E.RAISE == 1024
assert E.EXCEPTION_HANDLED == 2048
assert E.PY_UNWIND == 4096
assert E.PY_THROW == 8192
assert E.RERAISE == 16384
assert E.C_RETURN == 32768
assert E.C_RAISE == 65536
assert m.DISABLE is not m.MISSING
assert type(m.DISABLE) is object
assert type(m.MISSING) is object


# 2. Tool ID validation and lifecycle
for bad in (-1, 6, 100):
    try:
        m.use_tool_id(bad, "x")
        assert False
    except ValueError:
        pass
    try:
        m.get_tool(bad)
        assert False
    except ValueError:
        pass
    try:
        m.free_tool_id(bad)
        assert False
    except ValueError:
        pass

try:
    m.use_tool_id(T0, 123)
    assert False
except ValueError:
    pass

m.use_tool_id(T0, "tool-a")
assert m.get_tool(T0) == "tool-a"
try:
    m.use_tool_id(T0, "tool-b")
    assert False
except ValueError:
    pass

# C_RETURN / C_RAISE validation
for bad_ev in (E.C_RETURN, E.C_RAISE, E.CALL | E.C_RETURN, E.CALL | E.C_RAISE):
    try:
        m.set_events(T0, bad_ev)
        assert False
    except ValueError:
        pass

m.set_events(T0, E.CALL | E.C_RETURN | E.C_RAISE)
assert m.get_events(T0) == E.CALL
assert m._all_events() == {"CALL": 1 << T0}
m.set_events(T0, 0)
assert m._all_events() == {}

# Local event validation
def dummy():
    pass

try:
    m.get_local_events(T0, 42)
    assert False
except TypeError:
    pass
try:
    m.set_local_events(T0, 42, E.LINE)
    assert False
except TypeError:
    pass
try:
    m.set_local_events(T0, dummy.__code__, E.RAISE)
    assert False
except ValueError:
    pass

m.free_tool_id(T0)
assert m.get_tool(T0) is None
m.free_tool_id(T0)  # idempotent
try:
    m.set_events(T0, E.CALL)
    assert False
except ValueError:
    pass

# register_callback validation & return value
try:
    m.register_callback(T0, E.PY_START | E.PY_RETURN, lambda *a: None)
    assert False
except ValueError:
    pass
try:
    m.register_callback(T0, 0, lambda *a: None)
    assert False
except ValueError:
    pass

cb_a = lambda *a: None
cb_b = lambda *a: None
assert m.register_callback(T0, E.PY_START, cb_a) is None
assert m.register_callback(T0, E.PY_START, cb_b) is cb_a
assert m.register_callback(T0, E.PY_START, None) is cb_b

# sys.audit hook on register_callback
audited = []
def audit_hook(event, args):
    if event == "sys.monitoring.register_callback":
        audited.append((event, args))
sys.addaudithook(audit_hook)
m.register_callback(T0, E.PY_START, cb_a)
m.register_callback(T0, E.PY_START, None)
assert audited == [
    ("sys.monitoring.register_callback", (cb_a,)),
    ("sys.monitoring.register_callback", (None,)),
]
print("api: ok")


# 3. Lifecycle, LINE, INSTRUCTION, JUMP, BRANCH, DISABLE, restart_events
m.use_tool_id(T0, "t0")
m.use_tool_id(T1, "t1")

def sample_gen(n):
    for i in range(n):
        if i % 2 == 0:
            yield i
    return "done"

def run_gen():
    out = []
    for x in sample_gen(4):
        out.append(x)
    return out

events = []
m.register_callback(T0, E.PY_START, lambda c, o: events.append(("start", c.co_name)))
m.register_callback(T0, E.PY_RESUME, lambda c, o: events.append(("resume", c.co_name)))
m.register_callback(T0, E.PY_YIELD, lambda c, o, v: events.append(("yield", c.co_name, v)))
m.register_callback(T0, E.PY_RETURN, lambda c, o, v: events.append(("return", c.co_name, v)))
m.register_callback(T0, E.STOP_ITERATION, lambda c, o, exc: events.append(("stop", c.co_name, exc.value)))

m.set_local_events(T0, sample_gen.__code__, E.PY_START | E.PY_RESUME | E.PY_YIELD | E.PY_RETURN)
m.set_local_events(T0, run_gen.__code__, E.PY_START | E.PY_RETURN | E.STOP_ITERATION)
assert run_gen() == [0, 2]
m.set_local_events(T0, sample_gen.__code__, 0)
m.set_local_events(T0, run_gen.__code__, 0)
assert events == [
    ("start", "run_gen"),
    ("start", "sample_gen"),
    ("yield", "sample_gen", 0),
    ("resume", "sample_gen"),
    ("yield", "sample_gen", 2),
    ("resume", "sample_gen"),
    ("return", "sample_gen", "done"),
    ("stop", "run_gen", "done"),
    ("return", "run_gen", [0, 2]),
]
print("lifecycle: ok")


# 4. LINE + multi-tool priority + DISABLE + restart_events + gh108976
def line_fn():
    a = 1
    b = 2
    if a < b:
        c = 3
    else:
        c = 4
    return c

l0 = []
l1 = []
m.register_callback(T0, E.LINE, lambda c, ln: l0.append(ln - c.co_firstlineno))
m.register_callback(T1, E.LINE, lambda c, ln: l1.append(ln - c.co_firstlineno))
m.set_local_events(T0, line_fn.__code__, E.LINE)
m.set_local_events(T1, line_fn.__code__, E.LINE)
assert line_fn() == 3
assert l0 == [1, 2, 3, 4, 7]
assert l1 == [1, 2, 3, 4, 7]
m.set_local_events(T0, line_fn.__code__, 0)
m.set_local_events(T1, line_fn.__code__, 0)

# DISABLE per-tool independence and restart_events
hits = [0, 0]
def cb0(c, o):
    hits[0] += 1
    return m.DISABLE
def cb1(c, o):
    hits[1] += 1

m.register_callback(T0, E.PY_START, cb0)
m.register_callback(T1, E.PY_START, cb1)
m.set_events(T0, E.PY_START)
m.set_events(T1, E.PY_START)
dummy()
dummy()
assert hits == [1, 2]
m.restart_events()
dummy()
assert hits == [2, 3]
m.set_events(T0, 0)
m.set_events(T1, 0)

# gh108976: LINE callback disables INSTRUCTION at same instruction
ins_seen = []
def stop_on_line(c, ln):
    m.set_events(T0, 0)
m.register_callback(T0, E.LINE, stop_on_line)
m.register_callback(T0, E.INSTRUCTION, lambda c, o: ins_seen.append((c.co_name, o)))
m.set_events(T0, E.LINE | E.INSTRUCTION)
dummy()
m.set_events(T0, 0)
assert all(name != "dummy" for name, _ in ins_seen)
print("line_disable: ok")


# 5. CALL, C_RETURN, C_RAISE, CALL_FUNCTION_EX, LOAD_SUPER_ATTR
class Base:
    val = 99
    def meth(self, x):
        return x + 1

class Sub(Base):
    def meth(self, x):
        return super().meth(x)
    def bad_super(self, x):
        return super(x, self).meth(x)
    def get_val(self):
        return super().val

def call_target(a=10, b=20):
    return a + b

def call_driver():
    len([1, 2])
    [].append(7)
    s = Sub()
    assert s.meth(5) == 6
    assert s.get_val() == 99
    try:
        s.bad_super(1)
    except TypeError:
        pass
    try:
        int("bad")
    except ValueError:
        pass
    assert call_target(*(3, 4)) == 7
    assert call_target(*[]) == 30

clog = []
m.register_callback(T0, E.CALL, lambda c, o, f, a: clog.append(("call", f.__name__, "MISSING" if a is m.MISSING else a)))
m.register_callback(T0, E.C_RETURN, lambda c, o, f, a: clog.append(("c_ret", f.__name__, "MISSING" if a is m.MISSING else a)))
m.register_callback(T0, E.C_RAISE, lambda c, o, f, a: clog.append(("c_raise", f.__name__, "MISSING" if a is m.MISSING else a)))

for fn in (call_driver, Sub.meth, Sub.bad_super, Sub.get_val):
    m.set_local_events(T0, fn.__code__, E.CALL)
call_driver()
for fn in (call_driver, Sub.meth, Sub.bad_super, Sub.get_val):
    m.set_local_events(T0, fn.__code__, 0)

assert ("call", "len", [1, 2]) in clog
assert ("c_ret", "len", [1, 2]) in clog
assert ("call", "append", [7]) in clog
assert ("c_ret", "append", [7]) in clog
assert ("call", "super", "MISSING") in clog
assert ("c_ret", "super", "MISSING") in clog
assert ("call", "meth", 5) in clog
assert ("call", "super", 1) in clog
assert ("c_raise", "super", 1) in clog
assert ("call", "int", "bad") in clog
assert ("c_raise", "int", "bad") in clog
assert ("call", "call_target", 3) in clog
assert ("call", "call_target", "MISSING") in clog
print("calls: ok")


# 6. Exception events balance + illegal DISABLE + PY_THROW
def exc_work():
    try:
        try:
            1 / 0
        except ValueError:
            pass
    except ZeroDivisionError:
        pass

    def g():
        yield 1
    it = g()
    next(it)
    try:
        it.throw(IndexError)
    except IndexError:
        pass

elog = []
m.register_callback(T0, E.RAISE, lambda c, o, e: elog.append(("raise", type(e).__name__)))
m.register_callback(T0, E.RERAISE, lambda c, o, e: elog.append(("reraise", type(e).__name__)))
m.register_callback(T0, E.EXCEPTION_HANDLED, lambda c, o, e: elog.append(("handled", type(e).__name__)))
m.register_callback(T0, E.PY_UNWIND, lambda c, o, e: elog.append(("unwind", type(e).__name__)))
m.register_callback(T0, E.PY_THROW, lambda c, o, e: elog.append(("throw", type(e).__name__)))

m.set_events(T0, E.RAISE | E.RERAISE | E.EXCEPTION_HANDLED | E.PY_UNWIND | E.PY_THROW)
exc_work()
m.set_events(T0, 0)

assert ("throw", "IndexError") in elog
non_throw = [e for e in elog if e[0] != "throw"]
assert len(non_throw) % 2 == 0
for a, b in zip(non_throw[::2], non_throw[1::2]):
    assert a[0] in ("raise", "reraise")
    assert b[0] in ("handled", "unwind")
    assert a[1] == b[1]

# Illegal DISABLE on exception events removes callback and raises ValueError
def _raise_handle_reraise():
    try:
        1 / 0
    except ZeroDivisionError:
        raise

for ev in (E.RAISE, E.EXCEPTION_HANDLED, E.PY_UNWIND):
    m.register_callback(T0, ev, lambda *a: m.DISABLE)
    m.set_events(T0, ev)
    got_ve = False
    try:
        _raise_handle_reraise()
    except ValueError as ve:
        got_ve = "Cannot disable" in str(ve)
    finally:
        m.set_events(T0, 0)
        m.register_callback(T0, ev, None)
    assert got_ve
print("exceptions: ok")


# 7. Branch & Jump events in loop
def branch_loop():
    tot = 0
    for i in range(4):
        if i < 2:
            tot += 1
        else:
            tot += 10
    return tot

bj = []
m.register_callback(T0, E.BRANCH, lambda c, f, t: bj.append("branch"))
m.register_callback(T0, E.JUMP, lambda c, f, t: bj.append("jump"))
m.set_local_events(T0, branch_loop.__code__, E.BRANCH | E.JUMP)
assert branch_loop() == 22
m.set_local_events(T0, branch_loop.__code__, 0)
assert bj.count("branch") >= 9
assert bj.count("jump") >= 4
print("branch_jump: ok")


# 8. Multi-threaded safety (concurrent monitored execution + restart_events)
mt_count = [0]
mt_lock = threading.Lock()
def mt_fn(n):
    s = 0
    for i in range(n):
        s += i
    return s

def mt_cb(c, o):
    with mt_lock:
        mt_count[0] += 1

m.register_callback(T0, E.PY_START, mt_cb)
m.set_local_events(T0, mt_fn.__code__, E.PY_START)

def worker():
    for _ in range(20):
        assert mt_fn(10) == 45
        m.restart_events()

threads = [threading.Thread(target=worker) for _ in range(4)]
for t in threads:
    t.start()
for t in threads:
    t.join()

m.set_local_events(T0, mt_fn.__code__, 0)
assert mt_count[0] == 80
print("threaded: ok")

cleanup_tools()
print("ALL MONITORING TESTS OK")
