import asyncio
import contextlib
import sys


def run_jump(fn, jump_from, jump_to):
    first = fn.__code__.co_firstlineno
    jumped = False
    err = None

    def tracer(frame, event, arg):
        nonlocal jumped, err
        if frame.f_code is fn.__code__ and event == 'line' and not jumped:
            if frame.f_lineno - first == jump_from:
                jumped = True
                try:
                    frame.f_lineno = (first + jump_to) if type(jump_to) is int else jump_to
                except BaseException as e:
                    err = e
        return tracer

    out = []
    sys.settrace(tracer)
    try:
        fn(out)
    finally:
        sys.settrace(None)
    return out, err


# 1. Non-int (including str and bool) raises ValueError, not TypeError
def simple(out):
    out.append(1)
    out.append(2)


out, err = run_jump(simple, 2, "bad")
assert isinstance(err, ValueError) and "integer" in str(err), (out, err)
out, err = run_jump(simple, 2, True)
assert isinstance(err, ValueError) and "integer" in str(err), (out, err)


# 2. Jump to codeless line lands on next executable line (first_line_not_before)
def codeless(out):
    out.append(1)
    # comment line (offset +2)
    out.append(3)


out, err = run_jump(codeless, 1, 2)
assert err is None and out == [3], (out, err)


# 3. Jump to co_firstlineno (RESUME 0)
def jump_first(out):
    out.append(1)
    out.append(2)


out, err = run_jump(jump_first, 2, 0)
assert err is None and out == [1, 1, 2], (out, err)


# 4. Jump inside exception-handling finally preserves exception (picks best_stack)
def nested_finally(out):
    try:
        out.append(2)
        1 / 0
        return
    finally:
        out.append(6)
        out.append(7)


caught = None
try:
    out, err = run_jump(nested_finally, 6, 7)
except ZeroDivisionError as e:
    caught = e
assert isinstance(caught, ZeroDivisionError), f"expected ZeroDivisionError, got {caught!r}"


# 5. Jump between with blocks succeeds; jumping from outside into with fails
@contextlib.contextmanager
def cm():
    yield


def between_with(out):
    with cm():
        out.append(2)
    with cm():
        out.append(4)


out, err = run_jump(between_with, 2, 4)
assert err is None and out == [4], (out, err)


def into_with(out):
    out.append(1)
    with cm():
        out.append(3)


out, err = run_jump(into_with, 1, 3)
assert isinstance(err, ValueError) and "stack" in str(err), (out, err)


# 6. Jump out of inner with block inside outer with block
def nested_with(out):
    with cm():
        with cm():
            out.append(3)
        out.append(4)


out, err = run_jump(nested_with, 3, 4)
assert err is None and out == [4], (out, err)


# 7. Reject jumping into async for body
async def async_for_target(out):
    async def agen():
        yield 1
        yield 2

    out.append(5)
    async for x in agen():
        out.append(x)


def run_async_jump(coro_fn, jump_from, jump_to):
    first = coro_fn.__code__.co_firstlineno
    jumped = False
    err = None

    def tracer(frame, event, arg):
        nonlocal jumped, err
        if frame.f_code is coro_fn.__code__ and event == 'line' and not jumped:
            if frame.f_lineno - first == jump_from:
                jumped = True
                try:
                    frame.f_lineno = first + jump_to
                except BaseException as e:
                    err = e
        return tracer

    out = []
    sys.settrace(tracer)
    try:
        asyncio.run(coro_fn(out))
    finally:
        sys.settrace(None)
    return out, err


out, err = run_async_jump(async_for_target, 5, 7)
assert isinstance(err, ValueError) and "for loop" in str(err), (out, err)

print("OK")
