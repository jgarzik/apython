# Line and call events sys.settrace reports where CPython 3.12's compiler and
# eval loop put them:
#
# - a decorated def or class starts at its first decorator's line
#   (co_firstlineno, and the class body's first line event), and each
#   decorator is applied by a CALL at that decorator's own location,
#   innermost first;
# - leaving a `with` block early (break, continue, return) runs __exit__ at
#   the with statement's line;
# - a throw into a suspended generator -- throw(), close(), or dropping it --
#   is reported as a 'call' before the 'exception'.
import sys


def trace_of(fn, *args):
    base = fn.__code__.co_firstlineno
    events = []

    def tracer(frame, event, arg):
        name = frame.f_code.co_name
        if name in ("tracer", "trace_of"):
            return tracer
        events.append((name, frame.f_lineno - base, event))
        return tracer

    sys.settrace(tracer)
    try:
        fn(*args)
    except Exception as e:
        events.append(("raised", type(e).__name__))
    finally:
        sys.settrace(None)
    return events


def show(title, fn, *args):
    print("==", title)
    for e in trace_of(fn, *args):
        print("  ", e)


def deco(x):
    return lambda f: f


def decorated_class():
    @deco(1)
    @deco(
        2,
    )
    class K:
        attr = 1
    return K


def decorated_def():
    @deco(1)
    @deco(
        len([2]),
    )
    def inner():
        return 1
    return inner()


def decorated_async():
    @deco(1)
    async def coro():
        pass
    return coro


show("decorated class", decorated_class)
show("decorated def", decorated_def)
show("decorated async def", decorated_async)


def make():
    @deco(1)
    @deco(2)
    class C:
        def m(self):
            pass

    @deco(3)
    def f():
        pass

    @deco(4)
    async def g():
        pass

    def undecorated():
        pass

    return C, f, g, undecorated


C, f, g, undecorated = make()
base = make.__code__.co_firstlineno
print("firstlineno", f.__code__.co_firstlineno - base,
      g.__code__.co_firstlineno - base,
      undecorated.__code__.co_firstlineno - base,
      C.m.__code__.co_firstlineno - base)


class CM:
    def __enter__(self):
        return self

    def __exit__(self, *a):
        return None


def with_break():
    for i in range(2):
        with CM():
            break
    return 1


def with_continue():
    for i in range(2):
        with CM():
            continue
    return 1


def with_return():
    with CM():
        return 1


def nested_with_break():
    for i in range(1):
        with CM():
            with CM() as b:
                break
    return 1


def with_return_value_in_try():
    try:
        with CM():
            return [1, 2]
    finally:
        pass


show("with, break", with_break)
show("with, continue", with_continue)
show("with, return", with_return)
show("nested with, break", nested_with_break)
show("with in try, return a value", with_return_value_in_try)


def gen():
    try:
        yield 1
        yield 2
    finally:
        "finally"


def close_gen():
    g = gen()
    next(g)
    g.close()


def throw_gen():
    g = gen()
    next(g)
    g.throw(KeyError("k"))


def drop_gen():
    g = gen()
    next(g)
    del g


def any_gen():
    return any(gen())


show("close", close_gen)
show("throw", throw_gen)
show("drop", drop_gen)
show("any() leaves the generator", any_gen)


# A tracer that raises on the throw's 'call' event replaces the thrown
# exception with its own.
def raising_tracer_on_throw():
    g = gen()
    next(g)

    def tracer(frame, event, arg):
        if frame.f_code.co_name == "gen" and event == "call":
            raise RuntimeError("from the tracer")
        return tracer

    sys.settrace(tracer)
    try:
        g.throw(KeyError("k"))
    except BaseException as e:
        print("throw raised", type(e).__name__, e)
    finally:
        sys.settrace(None)


raising_tracer_on_throw()
