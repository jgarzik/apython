# How many arguments a slot wrapper takes, and what it says about a wrong count.
import array
import collections
from decimal import Decimal


def f():
    pass


def t(o, name, *a):
    try:
        r = "ok " + type(getattr(o, name)(*a)).__name__
    except Exception as e:
        r = "%s: %r" % (type(e).__name__, str(e))
    print(type(o).__name__, name, len(a), r)


descriptors = [f, property(), classmethod(f), staticmethod(f), int.__dict__["real"],
               int.__dict__["__add__"], str.__dict__["join"], dict.__dict__["fromkeys"], super(int, 3)]
for o in descriptors:
    for n in (0, 3):
        t(o, "__get__", *[None] * n)
for o in (property(), int.__dict__["real"]):
    for n in (0, 1, 3):
        t(o, "__set__", *[None] * n)
    for n in (0, 2):
        t(o, "__delete__", *[None] * n)

for o in (2, 2.5, 1j, Decimal(2), True):
    for name in ("__pow__", "__rpow__"):
        for n in (0, 3):
            t(o, name, *[1] * n)
    for name in ("__add__", "__mul__", "__rmul__"):
        for n in (0, 2):
            t(o, name, *[1] * n)

for o in ("a", b"a", bytearray(b"a"), [1], (1,), collections.deque([1]), array.array("i", [1])):
    for name in ("__mul__", "__rmul__", "__contains__", "__eq__"):
        for n in (0, 2):
            t(o, name, *[1] * n)
    t(o, "__len__", 1)
    t(o, "__repr__", 1)
    t(o, "__setattr__", 1)
    t(o, "__delattr__")
    if hasattr(o, "__setitem__"):
        t(o, "__setitem__", 1)
        t(o, "__delitem__")
        t(o, "__imul__")
        t(o, "__iadd__", 1, 2)
for o in (b"a", bytearray(b"a"), memoryview(b"a"), array.array("i")):
    t(o, "__buffer__")
    t(o, "__buffer__", 1, 2)
for o in ({}.keys(), {}.items()):
    t(o, "__contains__")
for o in (list[int], int | str):
    t(o, "__getitem__")
    t(o, "__or__")
    t(o, "__ror__", 1, 2)
t(ValueError(), "__getattribute__")
for o in (iter([1]), iter((1,)), iter({1: 1}), iter({1}), iter(range(3)), reversed([1]), iter("a")):
    t(o, "__length_hint__", 1)
for o in (iter([1]), iter((1,)), iter(range(3))):
    t(o, "__setstate__")


# An unstarted generator is finished by __del__, as by close().
def g():
    try:
        yield 1
    finally:
        print("finally")


a = g()
print(a.__del__(), list(a))
a = g()
next(a)
print(a.__del__(), list(a))
