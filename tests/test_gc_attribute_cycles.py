# A cycle through an object's own attributes is collected, whatever type
# keeps them.
import functools, gc, io, types, weakref
from collections import OrderedDict


class NS(types.SimpleNamespace):
    __slots__ = ("s",)


class OD(OrderedDict):
    pass


class Token:
    pass


def check(name, make):
    obj = make()
    tok = Token()
    obj.me = [obj]
    obj.token = tok
    ref = weakref.ref(tok)
    del obj, tok
    gc.collect()
    print(name, ref() is None)


gc.collect()
for name, make in [
    ("SimpleNamespace", types.SimpleNamespace),
    ("SimpleNamespace subclass", NS),
    ("OrderedDict", OrderedDict),
    ("OrderedDict subclass", OD),
    ("partial", lambda: functools.partial(len)),
    ("lru_cache", lambda: functools.lru_cache(None)(len)),
    ("staticmethod", lambda: staticmethod(len)),
    ("classmethod", lambda: classmethod(len)),
    ("BytesIO", io.BytesIO),
    ("module", lambda: types.ModuleType("m")),
    ("ValueError", ValueError),
]:
    check(name, make)

n = NS(a=1); n.s = n; t = Token(); n.t = t; r = weakref.ref(t)
print(n.a, gc.is_tracked(types.SimpleNamespace(a=[])))
del n, t; gc.collect(); print(r())
for i in range(1000):
    NS(a=i), types.SimpleNamespace(b=[i])
print("done")
