"""Regression tests for IR optimizer line-number preservation under sys.settrace."""

import sys


def trace_events(func):
    events = []
    first = func.__code__.co_firstlineno

    def tracer(frame, event, arg):
        if frame.f_code is func.__code__:
            events.append((frame.f_lineno - first, event))
        return tracer

    sys.settrace(tracer)
    try:
        func()
    finally:
        sys.settrace(None)
    return events


def f_while_zero():
    x = 1
    del x
    while 0:
        pass
    x = 1


def f_if_zero():
    x = 1
    del x
    if 0:
        pass
    x = 1


def f_if_one_else():
    x = 1
    if 1:
        y = 2
    else:
        y = 3
    z = 4


def f_return_after_if():
    x = 1
    if x:
        y = 2
    else:
        y = 3
    return None


assert trace_events(f_while_zero) == [
    (0, "call"),
    (1, "line"),
    (2, "line"),
    (3, "line"),
    (5, "line"),
    (5, "return"),
], trace_events(f_while_zero)

assert trace_events(f_if_zero) == [
    (0, "call"),
    (1, "line"),
    (2, "line"),
    (3, "line"),
    (5, "line"),
    (5, "return"),
], trace_events(f_if_zero)

assert trace_events(f_if_one_else) == [
    (0, "call"),
    (1, "line"),
    (2, "line"),
    (3, "line"),
    (6, "line"),
    (6, "return"),
], trace_events(f_if_one_else)

assert trace_events(f_return_after_if) == [
    (0, "call"),
    (1, "line"),
    (2, "line"),
    (3, "line"),
    (6, "line"),
    (6, "return"),
], trace_events(f_return_after_if)

print("OPT_SETTRACE_LINES_OK")
