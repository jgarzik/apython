"""LOAD_ATTR on a module, whose value a warm site finds by its place in the
module's dict: what must still be noticed there."""

import dis
import sys
import threading
import types


def read(m):
    return m.value


def call(m):
    return m.answer(2)


def read_dict(m):
    return m.__dict__


def warm(f, m):
    for _ in range(50):
        f(m)
    return f(m)


def show(label, f, m):
    try:
        print(label, f(m))
    except AttributeError as e:
        print(label, "AttributeError", e)


one = types.ModuleType("one")
one.value = 1
one.answer = lambda x: x + 40
two = types.ModuleType("two")
two.other = 0
two.value = 2
two.answer = lambda x: x + 50

print(warm(read, one), warm(call, one))
one.value = "rebound"
one.answer = lambda x: -x
print(read(one), call(one))
print(read(two), call(two), read(one), call(one))
print(warm(read, two), [read(m) for m in (one, two, one, two)])

# Gone, back again, and at another place in the dict.
del one.value
show("deleted", read, one)
one.value = "back"
print(read(one))
warm(read, one)
del one.value
one.filler = None
show("deleted, with another after it", read, one)
one.value = "again"
print(read(one))

# The dict grows, and is emptied.
warm(read, one)
for i in range(500):
    setattr(one, "extra%d" % i, i)
print(read(one), one.extra499)
warm(read, one)
one.__dict__.clear()
show("cleared", read, one)
one.__dict__.update(a=1, b=2, value="refilled")
print(read(one))

# PEP 562, which answers only for a name that is absent.
hooked = types.ModuleType("hooked")
hooked.value = "stored"
warm(read, hooked)
hooked.__getattr__ = lambda name: "hook:" + name
print(read(hooked))
del hooked.value
print(read(hooked), read(hooked))
hooked.value = "stored again"
print(read(hooked))

# Other objects at the same site.


class Thing:
    value = "class"

    def answer(self, x):
        return "method", x


class Module(types.ModuleType):
    @property
    def value(self):
        return "property"

    def answer(self, x):
        return "its method", x


special = Module("special")
special.__dict__["answer"] = lambda x: ("stored", x)
for m in (two, Thing(), two, special, two, Thing, two):
    warm(read, two)
    warm(call, two)
    print(read(m), end=" ")
    if m is not Thing:
        print(call(m), end=" ")
print()
for x in 1, 1.5, None, "s":
    warm(read, two)
    show(type(x).__name__, read, x)

# A module's dict holds values, not descriptors to run.
two.value = property(lambda self: "run")
print(type(warm(read, two)).__name__)
two.value = staticmethod(len)
print(type(warm(read, two)).__name__)
two.value = None
print(warm(read, two))

# __dict__ is the dict, whatever the dict has under that name.
print(warm(read_dict, two) is vars(two))
two.__dict__["__dict__"] = "not this"
print(read_dict(two) is vars(two))

# A key that is equal to the name but not a str.


class Name(str):
    pass


odd = types.ModuleType("odd")
odd.__dict__[Name("value")] = "under a str subclass"
print(warm(read, odd))

# The last reference to the module is the one on the stack.


def fresh():
    m = types.ModuleType("fresh")
    m.value = ["kept"]
    return m


def read_fresh():
    return fresh().value


for _ in range(50):
    read_fresh()
print(read_fresh())

# The bytecode does not show it.
print([i.opname for i in dis.get_instructions(read)])
print(read.__code__.co_code == compile(
    "def f(m):\n    return m.value\n", "x", "exec").co_consts[0].co_code)


# Readers while another thread rebinds, deletes and grows.
shared = types.ModuleType("shared")
shared.value = 0
shared.answer = lambda x: x
warm(read, shared)
warm(call, shared)
stop = False
problems = []


def reader():
    try:
        while not stop:
            try:
                v = read(shared)
                if not isinstance(v, (int, tuple)):
                    raise TypeError(v)
            except AttributeError:
                pass
            if call(shared) != 2:
                raise ValueError
    except BaseException as e:
        problems.append(repr(e))


threads = [threading.Thread(target=reader) for _ in range(4)]
for t in threads:
    t.start()
for i in range(3000):
    shared.value = (i, str(i))
    if i % 7 == 0:
        del shared.value
        setattr(shared, "grow%d" % i, i)
        shared.value = i
stop = True
for t in threads:
    t.join()
print(problems)
print(sys.intern("value") in vars(shared))


# The names a module is made with are interned, as the ones in code are.
import itertools
import math
import operator
import time

fresh_name = "".join(["val", "ue"])
for m in (sys, math, time, itertools, operator, types, threading,
          sys.modules["builtins"], sys.modules["__main__"]):
    print(m.__name__, [k for k in list(vars(m)) if k.isidentifier()
                       and k != "_" and sys.intern("".join([k[:1], k[1:]])) is not k])

named = types.ModuleType("named")


class Plain:
    pass


for o in named, Plain(), Plain:
    setattr(o, "".join(["att", "ached"]), 1)
    object.__setattr__(named, "".join(["gene", "ric"]), 2)
    print([k for k in vars(o) if k == "attached" and k is not sys.intern("attached")],
          o.attached)
print([k for k in vars(named) if k is sys.intern("generic")], named.generic)


class Key(str):
    pass


setattr(named, Key("keyed"), 3)
print(named.keyed, [type(k).__name__ for k in vars(named) if k == "keyed"])
