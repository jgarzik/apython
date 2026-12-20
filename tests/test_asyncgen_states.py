# Every state an async generator's awaitables can be left in, driven by hand.
import itertools
import sys
import warnings

warnings.simplefilter("ignore")


class Wait:
    def __await__(self):
        return (yield "wait")


async def plain():
    yield 1
    yield 2


async def ignores():
    while True:
        try:
            yield 1
        except GeneratorExit:
            pass


async def awaits():
    try:
        yield 1
        await Wait()
        yield 0
    except ValueError:
        await Wait()
        yield "caught"
    finally:
        await Wait()


async def fails():
    try:
        yield 1
    finally:
        raise KeyError(5)


make = {
    "aclose": lambda g: g.aclose(),
    "anext": lambda g: g.__anext__(),
    "asend": lambda g: g.asend(3),
    "athrow": lambda g: g.athrow(ValueError(1)),
    "exit": lambda g: g.athrow(GeneratorExit),
    "bad": lambda g: g.athrow(5),
    "none": lambda g: g.athrow(),
}
drive = {
    "send": lambda a: a.send(None),
    "value": lambda a: a.send(7),
    "throw": lambda a: a.throw(KeyError(2)),
    "exit": lambda a: a.throw(GeneratorExit),
    "bad": lambda a: a.throw(6),
    "close": lambda a: a.close(),
}


def show(f, *args):
    try:
        return f(*args)
    except BaseException as e:
        return " ".join([type(e).__name__, *map(str, e.args)])


unraisable = []
sys.unraisablehook = lambda u: unraisable.append(str(u.exc_value))
for f in plain, ignores, awaits, fails:
    for started, first, how in itertools.product((False, True), make, drive):
        if f is awaits and started and first not in ("anext", "asend"):
            continue                        # (Releases of 3.12 differ here too.)
        g = f()
        if started:
            show(g.__anext__().send, None)
        a = show(make[first], g)
        results = [show(drive[how], a)]
        # (Releases of 3.12 differ on using aclose() and athrow() up.)
        for again in ("send", "value") if first in ("anext", "asend") else ():
            results += [show(drive[again], a)]
        for then in "anext", "aclose", "athrow":
            results += [show(drive["send"], show(make[then], g)), g.ag_running]
        a = g = None
        print(f.__name__, started, first, how, results)
print(len(unraisable), sorted(set(unraisable)))


# The hooks: every method is a first use, and a closed generator is not handed
# to the finalizer again.
for name in make:
    for closed in False, True:
        seen = []
        old = sys.get_asyncgen_hooks()
        sys.set_asyncgen_hooks(firstiter=lambda g: seen.append("first"),
                               finalizer=lambda g: seen.append("final"))
        g = plain()
        make[name](g)
        make[name](g)
        if closed:
            show(g.aclose().send, None)
        g = None
        sys.set_asyncgen_hooks(firstiter=lambda g: 1 / 0)
        seen.append(show(make[name], plain()))
        sys.set_asyncgen_hooks(*old)
        print(name, closed, seen)

print(show(plain().aclose().throw, ValueError, "x", None, 4))
print(show(plain().asend(1).throw, ValueError, "x"))
