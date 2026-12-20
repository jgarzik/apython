"""throw() into a generator that has not started: a StopIteration comes back unchanged."""
import tokenize


def show(name, f):
    try:
        print(name, "returned", f())
    except BaseException as e:
        print(name, type(e).__name__, e, repr(e.__cause__), repr(e.__context__))


def g():
    yield 1


def outer():
    yield from g()


async def c():
    pass


async def ag():
    yield 1


def drive(a):
    try:
        a.send(None)
    except StopIteration as e:
        return e.value


def started(make, exc):
    x = make()
    next(x)
    return x.throw(exc)


def finished(exc):
    x = g()
    list(x)
    return x.throw(exc)


def after(exc):
    x = g()
    try:
        x.throw(exc)
    except BaseException:
        pass
    return next(x, "done"), x.gi_frame


async def astarted(exc):
    x = ag()
    await x.asend(None)
    await x.athrow(exc)


for exc in (StopIteration, StopIteration(5), StopAsyncIteration, ValueError("x"), GeneratorExit):
    print("--", repr(exc))
    show("generator", lambda: g().throw(exc))
    show("expression", lambda: (i for i in "a").throw(exc))
    show("delegating", lambda: outer().throw(exc))
    show("coroutine", lambda: c().throw(exc))
    show("async", lambda: drive(ag().athrow(exc)))
    show("async started", lambda: drive(astarted(exc)))
    show("started", lambda: started(g, exc))
    show("started delegating", lambda: started(outer, exc))
    show("finished", lambda: finished(exc))
    show("after", lambda: after(exc))


# The C tokenizer reads lines through a generator's throw here, and takes a
# StopIteration from it as the end of the input.
show("tokenize", lambda: [t.string for t in tokenize.generate_tokens(lambda: g().throw(StopIteration))])
