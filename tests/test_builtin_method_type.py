"""builtin_method: what a C method that asks for its defining class binds as."""
import array
import asyncio
import io
import itertools
import lzma
import os
import pickle
import queue
import re
import sys
import types
import weakref

pattern = re.compile("a(b)?")
M = type(pattern.match)
B = types.BuiltinFunctionType
print(M, M.__mro__, M.__name__, M.__qualname__, M.__module__, M.__doc__)
print(M.__base__ is B, M in B.__subclasses__(), M is types.BuiltinMethodType)


def t(f, *args):
    try:
        r = f(*args)
    except Exception as e:
        r = type(e).__name__, str(e)
    print(r)


t(M)
t(M, 1)
t(type, "Q", (M,), {})
t(setattr, M, "x", 1)

# Which methods are, and which of their neighbours are not.
loop = asyncio.new_event_loop()
future = loop.create_future()
with os.scandir("/") as entries:
    entry = next(entries)
objects = [pattern, pattern.match("ab"), pattern.scanner("ab"), array.array("i"),
           io.BytesIO(), io.StringIO(), io.BufferedReader(io.BytesIO()),
           io.BufferedWriter(io.BytesIO()), queue.SimpleQueue(),
           pickle.Pickler(io.BytesIO()), pickle.Unpickler(io.BytesIO()),
           future, entry, [], "", 1, itertools.count()]
for obj in objects:
    print(type(obj).__name__, [
        name for name, value in sorted(vars(type(obj)).items())
        if type(value).__name__ == "method_descriptor"
        and type(getattr(obj, name)) is M])
future.cancel()
loop.close()

bound = pattern.match
print(repr(bound).startswith("<built-in method match of re.Pattern object at 0x"))
print(bound.__name__, bound.__qualname__, bound.__self__ is pattern, bound.__module__,
      bound.__text_signature__)
print(isinstance(bound, B), callable(bound), bound == pattern.match, hash(bound) == hash(pattern.match),
      bound != pattern.search, bound == re.compile("b").match)
print(weakref.ref(bound)() is bound, bound.__reduce__()[1][1])
print(pickle.loads(pickle.dumps(bound))("ab").group())
t(bound)
t(bound, 1, 2, 3, 4, 5)
t(lambda: bound("ab", nope=1))


# In a class it does not bind again; called in every way it answers the same.
class Holder:
    match = pattern.match
    append = [].append


h = Holder()
print(h.match is Holder.match, h.match("ab").span(), type(h.append) is B)


def call(f, s):
    return f(s)


for _ in range(50):
    assert call(pattern.match, "ab").span() == call(h.match, "ab").span() == (0, 2)
    assert pattern.match("ab", 0).span() == h.match("ab", endpos=1).span()[:1] + (2,)
    assert list(map(bound, ["ab", "c"]))[1] is None

import inspect
print(inspect.isbuiltin(bound), inspect.isroutine(bound), inspect.signature(bound))

seen = []
sys.setprofile(lambda f, e, a: e.startswith("c_") and seen.append((e, a.__name__, type(a).__name__)))
pattern.match("ab")
bound("ab")
sys.setprofile(None)
print(seen[:4])
