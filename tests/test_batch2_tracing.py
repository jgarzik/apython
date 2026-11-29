"""Differential tests for Batch 2 Unlocker 7:
- frame.f_lineno jump forward/backward, jump out of for loop, jump out of except
- frame.f_lineno error checks (outside tracer, call/return/exception events,
  before/after block, into for/except/with block, non-int)
- setting frame.f_trace on an already-running frame does not re-fire current line
- synthetic jumps (if/else, try/except) do not emit spurious header line events
- pdb jump command via PdbTestInput does not hang
"""

import io
import pdb
import sys


# 1. Clean line events for if/else and try/except (no spurious header jump lines)
def trace_events(fn):
    events = []
    base = fn.__code__.co_firstlineno
    def tracer(frame, event, arg):
        if frame.f_code is fn.__code__:
            events.append((frame.f_lineno - base, event))
            return tracer
        return None
    sys.settrace(tracer)
    try:
        fn()
    finally:
        sys.settrace(None)
    return events


def f_if_else():
    x = 1
    if x:
        y = 2
    else:
        y = 3
    return y


ev_if = trace_events(f_if_else)
assert ev_if == [(0, "call"), (1, "line"), (2, "line"), (3, "line"), (6, "line"), (6, "return")], ev_if


def f_try_no_exc():
    try:
        x = 1
    except ValueError:
        x = 2
    y = 3
    return x + y


ev_try = trace_events(f_try_no_exc)
assert ev_try == [(0, "call"), (1, "line"), (2, "line"), (5, "line"), (6, "line"), (6, "return")], ev_try
print("line_events_ok")


# 2. Setting frame.f_trace on an already-running caller does not re-fire current line
seen_after_arm = []
def arm_caller():
    f = sys._getframe(1)
    def t(frame, event, arg):
        if event == "line":
            seen_after_arm.append(frame.f_lineno - caller_fn.__code__.co_firstlineno)
        return t
    f.f_trace = t
    sys.settrace(t)

def caller_fn():
    arm_caller()      # line +1: must NOT fire a line event after arm_caller returns!
    a = 10            # line +2
    b = 20            # line +3
    sys.settrace(None)
    return a + b

assert caller_fn() == 30
assert seen_after_arm == [2, 3, 4], seen_after_arm
print("arm_ftrace_ok")


# 3. frame.f_lineno jump forward (skipping lines) and backward (looping)
def jump_forward():
    out = []
    out.append(1)     # +2
    out.append(2)     # +3 (skipped)
    out.append(3)     # +4 (skipped)
    out.append(4)     # +5
    return out

def run_with_jump(fn, from_rel, to_rel, max_jumps=1, on_event="line"):
    base = fn.__code__.co_firstlineno
    jumps = [0]
    err = [None]
    def tracer(frame, event, arg):
        if frame.f_code is fn.__code__:
            if event == on_event and frame.f_lineno == base + from_rel and jumps[0] < max_jumps:
                jumps[0] += 1
                try:
                    frame.f_lineno = base + to_rel
                except BaseException as e:
                    err[0] = e
            return tracer
        return None
    sys.settrace(tracer)
    try:
        res = fn()
    finally:
        sys.settrace(None)
    return res, err[0]

res, err = run_with_jump(jump_forward, 3, 5)
assert err is None and res == [1, 4], (res, err)

def jump_backward():
    out = []
    out.append("a")   # +2
    out.append("b")   # +3
    return out

res, err = run_with_jump(jump_backward, 3, 2, max_jumps=1)
assert err is None and res == ["a", "a", "b"], (res, err)

# Jump OUT of a for-loop (must unwind iterator from value stack)
def jump_out_for():
    out = []
    for i in range(5):   # +2
        out.append(i)    # +3
        if i == 1:       # +4
            pass         # +5 -> jump to +6
    out.append("done")   # +6
    return out

res, err = run_with_jump(jump_out_for, 5, 6)
assert err is None and res == [0, 1, "done"], (res, err)

# Jump OUT of an except block (must unwind handled_exception / exc_depth)
def jump_out_except():
    out = []
    try:
        1 / 0
    except ZeroDivisionError:
        out.append("caught")   # +5
        out.append("skip")     # +6 -> jump to +7
    out.append(sys.exc_info()[0])  # +7: must be None after jumping out!
    return out

res, err = run_with_jump(jump_out_except, 6, 7)
assert err is None and res == ["caught", None], (res, err)
print("jump_ok")


# 4. frame.f_lineno error checks
try:
    sys._getframe().f_lineno = 1
    assert False
except ValueError as e:
    assert "trace function" in str(e), str(e)

_, err = run_with_jump(jump_forward, 0, 2, on_event="call")
assert isinstance(err, ValueError) and "call" in str(err), err

_, err = run_with_jump(jump_forward, 6, 2, on_event="return")
assert isinstance(err, ValueError) and "line" in str(err), err

_, err = run_with_jump(jump_forward, 2, -5)
assert isinstance(err, ValueError) and "before" in str(err), err

_, err = run_with_jump(jump_forward, 2, 100)
assert isinstance(err, ValueError) and "after" in str(err), err

def jump_into_for():
    x = 1            # +1 -> jump to +3 (illegal: inside for)
    for i in [1, 2]: # +2
        x += i       # +3
    return x

_, err = run_with_jump(jump_into_for, 1, 3)
assert isinstance(err, ValueError), err

def jump_into_except():
    x = 1            # +1 -> jump to +5 (illegal: inside except)
    try:             # +2
        x = 2        # +3
    except ValueError:  # +4
        x = 3        # +5
    return x

_, err = run_with_jump(jump_into_except, 1, 5)
assert isinstance(err, ValueError) and "except" in str(err), err
print("jump_errors_ok")


# 5. pdb jump over a loop completes cleanly without hanging
def pdb_target_clean():
    out = []
    i = 0
    base = pdb_target_clean.__code__.co_firstlineno
    cmds = f"next\njump {base + 10}\ncontinue\n"
    p = pdb.Pdb(stdin=io.StringIO(cmds), stdout=io.StringIO(), nosigint=True, readrc=False)
    p.set_trace()
    out.append("before")        # +7
    for i in range(3):          # +8
        out.append("bad")       # +9
    out.append("after")         # +10
    return out

assert pdb_target_clean() == ["before", "after"]
print("pdb_jump_ok")
print("ALL_OK")
