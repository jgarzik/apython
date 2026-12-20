# _contextvars: the types, what they refuse, and what a copy or an iterator
# sees of later changes.
import contextvars
import copy
import gc
import pickle
import re
import threading
import weakref
from contextvars import Context, ContextVar, Token, copy_context


def show(label, f, *a, **k):
    try:
        r = repr(f(*a, **k))
    except BaseException as e:
        r = "%s: %s" % (type(e).__name__, e)
    print(label, "->", re.sub(r"0x[0-9a-f]+", "0x..", r))


print("--- ContextVar")
show("plain", ContextVar, "a")
show("default", ContextVar, "a", default=[1])
show("none default", ContextVar, "a", default=None)
show("no name", ContextVar)
show("two names", ContextVar, "a", "b")
show("int name", ContextVar, 1)
show("bad keyword", ContextVar, "a", foo=1)
show("name keyword", ContextVar, name="a")
v = ContextVar("v")
d = ContextVar("d", default=7)
print(v.name, d.name, hash(v) == hash(v), v == v, v == d, v != d)
show("set name", setattr, v, "name", "x")
show("unset", v.get)
show("unset with one", v.get, 5)
show("two defaults", v.get, 5, 6)
show("default var", d.get)
show("default var, argument", d.get, 8)
show("get keyword", v.get, default=1)
show("set none", v.set)
show("subscript", lambda: ContextVar[int])
show("lookup args", lambda: v.get())
try:
    v.get()
except LookupError as e:
    print(e.args[0] is v, type(e))

print("--- Token")
t = v.set(10)
show("token", lambda: t)
print(t.var is v, t.old_value is Token.MISSING, repr(Token.MISSING), type(Token.MISSING).__name__)
t2 = v.set(11)
print(t2.old_value, v.get())
show("reset other var", d.reset, t2)
show("reset", v.reset, t2)
print(v.get())
show("reset again", v.reset, t2)
show("used", lambda: t2)
show("reset int", v.reset, 5)
show("other context", Context().run, v.reset, t)
v.reset(t)
show("back to unset", v.get)
show("make one", Token)
show("make one, with words", Token, 1, a=2)
show("hash", hash, t)
show("subscript", lambda: Token[int])
show("set old", setattr, t, "old_value", 1)

print("--- Context")
c = Context()
show("empty", lambda: c)
show("argument", Context, 1)
show("keyword", Context, a=1)
show("hash", hash, c)
show("run nothing", c.run)
show("run keyword only", c.run, a=1)
show("run int", c.run, 5)
show("key", c.__getitem__, 1)
show("missing", c.__getitem__, v)
show("in", lambda: 1 in c)
show("get", c.get, 1)
show("get none", c.get)
show("get missing", c.get, v)
show("get missing, default", c.get, v, 3)
print(len(c), list(c), v in c)


def body(a, *b, k=0):
    v.set(a)
    d.set(k)
    show("nested", c.run, print)
    return a, b, k


print(c.run(body, 1, 2, 3, k=4))
print(len(c), c[v], c[d], v in c, sorted(x.name for x in c))
print(sorted(c.values()), sorted((k.name, x) for k, x in c.items()), len(list(c.keys())))
show("outside", v.get)
show("raises", c.run, lambda: 1 / 0)
print(c.run(v.get))

print("--- copies")
e = c.copy()
print(e == c, e != c, e == 1, e is c, c == Context())
e.run(v.set, 99)
print(e[v], c[v], e == c)
c.run(v.set, 100)
print(e[v], c[v])
show("order", lambda: e < c)
it = iter(c)
vals = c.values()
c.run(ContextVar("new").set, 5)
print(len(list(it)), len(list(vals)), len(c))


def inner():
    items = copy_context()
    it = iter(items)
    mine = iter(copy_context().items())
    tok = v.set("later")
    print(len(list(it)), [x for k, x in mine if k is v], v.get(), items[v])
    v.reset(tok)
    print(v.get())


c.run(inner)

print("--- threads")
v.set("main")
seen = []
th = threading.Thread(target=lambda: seen.append(v.get("unset")))
th.start()
th.join()
print(seen, v.get())


class Noisy:
    def __del__(self):
        print("dropped")


def worker():
    v.set(Noisy())


th = threading.Thread(target=worker)
th.start()
th.join()
print("joined")

print("--- objects")
r = weakref.ref(c)
print(r() is c)
show("weak var", weakref.ref, v)
show("weak token", weakref.ref, t)
show("pickle", pickle.dumps, c)
show("pickle var", pickle.dumps, v)
show("copy var", copy.copy, v)
for cls in Context, ContextVar, Token:
    show("subclass", type, "X", (cls,), {})
    print(cls.__module__, cls.__qualname__, cls.__hash__ is None)
    show("set attribute", setattr, cls, "zzz", 1)
show("new attribute", setattr, v, "zzz", 1)


class Cell:
    pass


def cycle():
    x = Cell()
    w = ContextVar("w", default=x)
    x.ctx = copy_context()
    x.ctx.run(w.set, x)
    x.tok = x.ctx.run(w.set, x)
    return weakref.ref(x)


gone = cycle()
gc.collect()
print(gone() is None)


class BadHash(str):
    def __hash__(self):
        raise ValueError("no")


show("bad hash", ContextVar, BadHash("x"))
print(ContextVar(type("S", (str,), {})("sub")).name)
