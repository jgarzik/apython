"""slice, range and partial keep their fields in read-only member descriptors."""
import functools
import inspect


class P(functools.partial):
    pass


class Hook(functools.partial):
    def __getattr__(self, name):
        return "hook " + name


CASES = [
    (slice, slice(1, "a", None), ("start", "stop", "step")),
    (range, range(1, 10, 3), ("start", "stop", "step")),
    (range, range(1 << 70, 1 << 80), ("start", "stop", "step")),
    (functools.partial, functools.partial(int, "7", base=8), ("func", "args", "keywords")),
    (P, P(int, "7", base=8), ("func", "args", "keywords")),
    (Hook, Hook(int), ("func", "args", "keywords", "other")),
]


def attempt(f):
    try:
        return f()
    except Exception as e:
        return type(e).__name__, str(e)


def read(obj, name):
    return getattr(obj, name)


for cls, obj, names in CASES:
    for name in names:
        descr = attempt(lambda: inspect.getattr_static(cls, name))
        print(cls.__name__, name, inspect.ismemberdescriptor(descr), inspect.isgetsetdescriptor(descr),
              type(descr).__name__)
        print("   ", [read(obj, name) for _ in range(4)][-1])
        print("   ", attempt(lambda: setattr(obj, name, 1)))
        print("   ", attempt(lambda: delattr(obj, name)))
        if not isinstance(descr, tuple):
            print("   ", repr(descr), descr.__objclass__, descr.__name__, attempt(lambda: descr.__get__(5)))
            print("   ", attempt(lambda: descr.__get__(obj)), attempt(lambda: descr.__set__(obj, 1)))


def store():
    s = slice(1)
    for _ in range(20):
        try:
            s.start = 2
        except AttributeError as e:
            last = str(e)
    return last, s


print(store())
