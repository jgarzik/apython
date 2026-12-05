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


# 12. Implicit StopIteration 'exception' trace events on FOR_ITER and SEND
def _trace_exc_details(fn):
    excs = []

    def tracer(frame, event, arg):
        if event == 'exception':
            excs.append((frame.f_code.co_name, type(arg[1]).__name__, arg[1].args))
        return tracer

    sys.settrace(tracer)
    try:
        fn()
    finally:
        sys.settrace(None)
    return excs


def _gen_none():
    yield 1


def _gen_val():
    yield 1
    return 42


def _for_gen_none():
    for _ in _gen_none():
        pass


def _for_gen_val():
    for _ in _gen_val():
        pass


def _yield_from_none():
    def outer():
        yield from _gen_none()

    for _ in outer():
        pass


def _yield_from_val():
    def outer():
        x = yield from _gen_val()
        return x

    for _ in outer():
        pass


assert _trace_exc_details(_for_gen_none) == []
assert _trace_exc_details(_for_gen_val) == [('_for_gen_val', 'StopIteration', (42,))]
assert _trace_exc_details(_yield_from_none) == [('outer', 'StopIteration', ())]
assert _trace_exc_details(_yield_from_val) == [
    ('outer', 'StopIteration', (42,)),
    ('_yield_from_val', 'StopIteration', (42,)),
]


def _async_for_trace():
    async def agen():
        yield 10

    async def runner():
        async for x in agen():
            pass

    coro = runner()
    try:
        coro.send(None)
    except StopIteration:
        pass


async_excs = [e for e in _trace_exc_details(_async_for_trace) if e[0] == 'runner']
assert async_excs == [
    ('runner', 'StopIteration', (10,)),
    ('runner', 'StopAsyncIteration', ()),
], f"async_excs: {async_excs}"


# 13. yield from resume does not re-fire 'line' on JUMP_BACKWARD_NO_INTERRUPT
def _subgen():
    yield 0
    return 1


def _outer_yf():
    x = yield from _subgen()
    return x


def _run_yf():
    g = _outer_yf()
    assert next(g) == 0
    try:
        next(g)
    except StopIteration as e:
        assert e.value == 1


yf_lines = []
_yf_first = _outer_yf.__code__.co_firstlineno


def _yf_tracer(frame, event, arg):
    if frame.f_code is _outer_yf.__code__ and event == 'line':
        yf_lines.append(frame.f_lineno - _yf_first)
    return _yf_tracer


sys.settrace(_yf_tracer)
try:
    _run_yf()
finally:
    sys.settrace(None)
assert yf_lines == [1, 2], f"yf_lines: {yf_lines}"


# 14. Replacing an existing f_trace on a live frame re-seeds line tracking
def _rearm_loop():
    seen = []
    i = 0
    while i < 2:
        f = sys._getframe()
        def _tr(frame, event, arg, cur=i):
            if frame is f and event == 'line':
                seen.append((cur, frame.f_lineno - f.f_code.co_firstlineno))
                sys.settrace(None)
            return _tr
        f.f_trace = _tr
        sys.settrace(_tr)
        i += 1
    return seen


assert _rearm_loop() == [(0, 12), (1, 12)], f"rearm: {_rearm_loop()}"


# 15. 'line' fires before 'opcode', and disabling tracing in 'line' suppresses 'opcode'
op_evs = []


def _op_target():
    a = 1
    return a


def _op_tracer(frame, event, arg):
    if frame.f_code is _op_target.__code__:
        if event == 'call':
            frame.f_trace_opcodes = True
        op_evs.append(event)
        if event == 'line':
            frame.f_trace = None
            return None
    return _op_tracer


sys.settrace(_op_tracer)
try:
    _op_target()
finally:
    sys.settrace(None)
assert op_evs == ['call', 'line'], f"op_evs: {op_evs}"


# 16. except* implicit return on NO_LOCATION reports f_lineno == None
star_ret_lines = []


def _except_star_noline():
    try:
        raise KeyError
    except* Exception as e:
        pass


def _star_ret_tracer(frame, event, arg):
    if frame.f_code is _except_star_noline.__code__ and event == 'return':
        star_ret_lines.append(frame.f_lineno)
    return _star_ret_tracer


sys.settrace(_star_ret_tracer)
try:
    _except_star_noline()
finally:
    sys.settrace(None)
assert star_ret_lines == [None], f"star_ret_lines: {star_ret_lines}"


# 17. Unwinding through finally preserves the finally body's last line on f_lineno
def _unwind_finally():
    try:
        1 / 0
    finally:
        x = 123


try:
    _unwind_finally()
except ZeroDivisionError as exc:
    tb = exc.__traceback__.tb_next
    base = _unwind_finally.__code__.co_firstlineno
    assert tb.tb_lineno - base == 2, f"tb_lineno: {tb.tb_lineno - base}"
    assert tb.tb_frame.f_lineno - base == 4, f"f_lineno: {tb.tb_frame.f_lineno - base}"

print("OK")
