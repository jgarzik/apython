# Where a frame's traceback entry points, and that it has only one.

def places(e):
    found = []
    tb = e.__traceback__
    while tb:
        code = tb.tb_frame.f_code
        line, end, col, endcol = list(code.co_positions())[tb.tb_lasti // 2]
        first = code.co_firstlineno
        found.append((code.co_name, line - first, end - first, col, endcol))
        tb = tb.tb_next
    return found


def show(f, *args):
    for _ in range(3):
        try:
            f(*args)
        except BaseException as e:
            result = type(e).__name__, str(e), places(e)[1:]
        else:
            result = "nothing raised"
    print(f.__name__, *result)


# Deleting what is unbound, a captured variable included.
def del_local(x):
    del x
    del (x)


def del_cell(x):
    def inner():
        return x
    del x
    del x


def del_free():
    x = 1

    def inner():
        nonlocal x
        del x
        del x
    inner()


def del_attribute(x):
    del x.real, x.imag


def del_item(x):
    del (x, [x[0],
             x[1]])


show(del_local, 1)
show(del_cell, 1)
show(del_free)
show(del_attribute, 1)
show(del_item, 1)


def bare_raise():
    raise


show(bare_raise)


# An exception that leaves an `async for`.
class Source:
    def __aiter__(self):
        return self

    async def __anext__(self):
        raise KeyError(1)


class Direct(Source):
    def __anext__(self):
        raise KeyError(2)


class NotAwaitable(Source):
    def __anext__(self):
        return 5


async def statement(source):
    async for x in source():
        pass


async def comprehension(source):
    return [x async for x in source()]


async def in_try(source):
    for _ in range(2):
        try:
            async for x in source():
                pass
        except ValueError:
            pass


def run(f, source):
    f(source).send(None)


for f in statement, comprehension, in_try:
    for source in Source, Direct, NotAwaitable:
        show(run, f, source)


# The group an except* makes of a bare exception points at its clause.  (Early
# releases of 3.12 left it without an entry.)
def star():
    try:
        raise KeyError(3)
    except* KeyError as e:
        del e.nothing


try:
    star()
except AttributeError as e:
    print(e, places(e)[1:], places(e.__context__) in ([], [("star", 3, 4, 4, 21)]))


# Raising a class calls it, and neither operand of `raise` is left referenced.
import sys


class Plain(Exception):
    pass


class Refuses(Exception):
    def __init__(self):
        raise KeyError("refused")


class Other(Exception):
    def __new__(cls, *args):
        return 5


def raise_class():
    raise Plain


def raise_from_class():
    raise Plain from Plain


def raise_refuses():
    raise Refuses


def raise_from_refuses():
    raise Plain from Refuses


def raise_other():
    raise Other


def raise_bad_cause():
    raise Plain from 5


def raise_bad():
    raise 5 from Plain


def raise_refuses_from():
    raise Refuses from Plain


classes = Plain, Refuses, Other
for f in (raise_class, raise_from_class, raise_refuses, raise_from_refuses, raise_other,
          raise_bad_cause, raise_bad, raise_refuses_from):
    show(f)
    before = [sys.getrefcount(c) for c in classes]
    for _ in range(50):
        try:
            f()
        except Exception:
            pass
    print([sys.getrefcount(c) - n < 5 for c, n in zip(classes, before)])
