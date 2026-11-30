import sys


def trace_events(fn, trace_lines=True):
    events = []
    first = fn.__code__.co_firstlineno

    def tracer(frame, event, arg):
        if frame.f_code is fn.__code__:
            if event == 'call' and not trace_lines:
                frame.f_trace_lines = False
            events.append((frame.f_lineno - first, event))
        return tracer

    sys.settrace(tracer)
    try:
        fn()
    finally:
        sys.settrace(None)
    return events


# 1. Implicit return after branching if/else (both trace_lines=True and False)
def ireturn_example():
    a = 5
    b = 5
    if a == b:
        b = a + 1
    else:
        pass


evs = trace_events(ireturn_example, trace_lines=True)
assert evs == [
    (0, 'call'),
    (1, 'line'),
    (2, 'line'),
    (3, 'line'),
    (4, 'line'),
    (4, 'return'),
], f"ireturn trace_lines=True: {evs}"

evs_skip = trace_events(ireturn_example, trace_lines=False)
assert evs_skip == [
    (0, 'call'),
    (4, 'return'),
], f"ireturn trace_lines=False: {evs_skip}"


# 2. Loop implicit return
def loop_example():
    for x in range(2):
        pass


evs_loop = trace_events(loop_example, trace_lines=True)
assert evs_loop == [
    (0, 'call'),
    (1, 'line'),
    (2, 'line'),
    (1, 'line'),
    (2, 'line'),
    (1, 'line'),
    (1, 'return'),
], f"loop: {evs_loop}"

evs_loop_skip = trace_events(loop_example, trace_lines=False)
assert evs_loop_skip == [
    (0, 'call'),
    (1, 'return'),
], f"loop skip: {evs_loop_skip}"


# 3. Named except cleanup & no duplicate 'exception' on RERAISE
def except_with_name():
    x = 1
    try:
        1 / 0
    except ZeroDivisionError as e:
        y = 2
    z = 3
    return z


evs_exc_name = trace_events(except_with_name)
assert evs_exc_name == [
    (0, 'call'),
    (1, 'line'),
    (2, 'line'),
    (3, 'line'),
    (3, 'exception'),
    (4, 'line'),
    (5, 'line'),
    (6, 'line'),
    (7, 'line'),
    (7, 'return'),
], f"except_with_name: {evs_exc_name}"


# 4. Except with finally (unmatched inner except re-raises without extra exception events)
def except_with_finally():
    x = 1
    try:
        try:
            1 / 0
        except ValueError:
            pass
    except ZeroDivisionError:
        pass
    finally:
        x = 2
    return x


evs_ef = trace_events(except_with_finally)
assert evs_ef == [
    (0, 'call'),
    (1, 'line'),
    (2, 'line'),
    (3, 'line'),
    (4, 'line'),
    (4, 'exception'),
    (5, 'line'),
    (7, 'line'),
    (8, 'line'),
    (10, 'line'),
    (11, 'line'),
    (11, 'return'),
], f"except_with_finally: {evs_ef}"


# 5. Return through finally
def return_through_finally():
    try:
        return 1
    finally:
        x = 2


evs_rf = trace_events(return_through_finally)
assert evs_rf == [
    (0, 'call'),
    (1, 'line'),
    (2, 'line'),
    (4, 'line'),
    (4, 'return'),
], f"return_through_finally: {evs_rf}"


# 6. Bare return on a distinct line (incl. > 65535 lines)
ns = {}
exec("def big():\n    x = 0\n" + "\n" * 65536 + "    x += 1\n    return\n", ns)
evs_big = trace_events(ns['big'])
assert evs_big == [
    (0, 'call'),
    (1, 'line'),
    (65538, 'line'),
    (65539, 'line'),
    (65539, 'return'),
], f"big: {evs_big}"


# 7. Raising inside an 'exception' trace callback replaces the in-flight exception
class TraceBoom(Exception):
    pass


def boom_on_exc(frame, event, arg):
    if event == 'exception':
        raise TraceBoom("from tracer")
    return boom_on_exc


def div_zero():
    1 / 0


caught = None
sys.settrace(boom_on_exc)
try:
    div_zero()
except BaseException as exc:
    caught = exc
finally:
    sys.settrace(None)

assert isinstance(caught, TraceBoom), f"expected TraceBoom, got {caught!r}"


# 8. Uninitialized f_lineno on 'call' across many recycled frames
def with_try_no_exc():
    try:
        x = 1
    except ValueError:
        x = 2
    y = 3


for _ in range(50):
    e = trace_events(with_try_no_exc)
    assert e[0] == (0, 'call'), f"bad call lineno: {e[0]}"
    assert e[-1] == (5, 'return'), f"bad return lineno: {e[-1]}"


# 9. try/except* no spurious try-line events
def try_except_star_caught():
    try:
        raise ValueError(1)
    except* ValueError as e:
        x = 1
    y = 2


evs_star = trace_events(try_except_star_caught)
assert evs_star == [
    (0, 'call'),
    (1, 'line'),
    (2, 'line'),
    (2, 'exception'),
    (3, 'line'),
    (4, 'line'),
    (5, 'line'),
    (5, 'return'),
], f"try_except_star_caught: {evs_star}"


# 10. One-line function & class body fire line event on entry line (f_lasti == 0)
def one_line(): return 42


evs_one = trace_events(one_line)
assert evs_one == [(0, 'call'), (0, 'line'), (0, 'return')], f"one_line: {evs_one}"


# 11. break and continue through finally emit the break/continue line before finally
def break_through_finally():
    for i in range(2):
        try:
            if i == 1:
                break
        finally:
            x = i


evs_bf = trace_events(break_through_finally)
assert evs_bf == [
    (0, 'call'),
    (1, 'line'),
    (2, 'line'),
    (3, 'line'),
    (6, 'line'),
    (1, 'line'),
    (2, 'line'),
    (3, 'line'),
    (4, 'line'),
    (6, 'line'),
    (6, 'return'),
], f"break_through_finally: {evs_bf}"


def continue_through_finally():
    for i in range(2):
        try:
            if i == 0:
                continue
        finally:
            x = i


evs_cf = trace_events(continue_through_finally)
assert evs_cf == [
    (0, 'call'),
    (1, 'line'),
    (2, 'line'),
    (3, 'line'),
    (4, 'line'),
    (6, 'line'),
    (1, 'line'),
    (2, 'line'),
    (3, 'line'),
    (6, 'line'),
    (1, 'line'),
    (1, 'return'),
], f"continue_through_finally: {evs_cf}"

print("OK")
