# What throw() does with its arguments: they go down a chain of `yield from` as
# they are, and the generator at the end of it is the one to look at them.
import asyncio
import traceback
import warnings

warnings.simplefilter("ignore")


def attempt(f, *args):
    try:
        return f(*args)
    except BaseException as e:
        return repr(e), repr(e.__context__)


def inner():
    try:
        yield 1
    except TypeError as e:
        print("inner saw", e)
        yield 2
    finally:
        print("inner finally")


def outer():
    try:
        yield from inner()
    except TypeError as e:
        print("outer saw", e)
        yield 3


def middle():
    try:
        yield from outer()
    finally:
        print("middle finally")


class Foreign:
    def __iter__(self):
        return self

    def __next__(self):
        return 5

    def throw(self, *args):
        print("throw", args)
        return 6


def foreign():
    yield from Foreign()


def plain_iterator():
    yield from iter([1, 2])


def finished():
    if 0:
        yield


class Refuses(Exception):
    def __init__(self):
        raise KeyError("refused")


class Other(Exception):
    def __new__(cls, *args):
        return 5


arguments = [(5,), (ValueError(1), 2), (ValueError, 1, 3), (None,), (1, 2, 3, 4), (),
             (Refuses,), (Other, 1), (ValueError, (1, 2)), (ValueError, ValueError(7)),
             (TypeError, None, None), (GeneratorExit,), (int, 3)]
for f in inner, outer, middle, foreign, plain_iterator:
    for args in arguments:
        g = f()
        print(f.__name__, args, next(g), attempt(g.throw, *args),
              attempt(g.send, None), g.gi_frame is None)
        g = f()
        print("  unstarted", attempt(g.throw, *args), g.gi_frame is None)
for args in arguments:
    g = finished()
    attempt(next, g)
    print("finished", args, attempt(g.throw, *args))


class Wait:
    def __await__(self):
        return (yield "wait")


async def awaits():
    await Wait()


async def catches():
    try:
        await awaits()
    except TypeError as e:
        print("coroutine saw", e)


for args in arguments:
    c = catches()
    c.send(None)
    print("coroutine", args, attempt(c.throw, *args), c.cr_frame is None)
    print("  again", attempt(c.throw, *args))
    c.close()


# The traceback argument becomes the exception's.
def raises():
    raise ValueError(9)


try:
    raises()
except ValueError as e:
    tb = e.__traceback__


def names(e):
    return [x.name for x in traceback.extract_tb(e.__traceback__)]


def reraises():
    try:
        yield 1
    except ValueError as e:
        print("  inside", names(e))
        raise


def delegates():
    yield from reraises()


for f in reraises, delegates:
    for args in ((ValueError, None, tb), (ValueError(3), None, tb), (ValueError, ValueError(4), tb),
                 (ValueError(5).with_traceback(tb),), (ValueError, ValueError(6).with_traceback(tb)),
                 (ValueError(8), None, None)):
        for started in True, False:
            g = f()
            if started:
                next(g)
            try:
                g.throw(*args)
            except ValueError as e:
                print(f.__name__, started, names(e))


# The same through an async generator's awaitables.
async def agen():
    try:
        yield 0
        await Wait()
    except ValueError as e:
        yield names(e), (1, 2)


for args in (ValueError, None, tb), (ValueError(1),), (5,):
    g = agen()
    print(attempt(g.__anext__().send, None))
    print(attempt(g.athrow(*args).send, None))
    g = agen()
    print(attempt(g.asend(None).throw, *args))
