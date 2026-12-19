# A weak reference's repr, and a callback that cannot be called.
import io
import re
import sys
import weakref


def addr(text):
    return re.sub(r"0x[0-9a-f]+", "ADDR", text)


class Named:
    __name__ = "a name"


class Numbered:
    __name__ = 5


class Plain:
    pass


def function():
    pass


for obj in (Plain(), Named(), Numbered(), function, Plain, {1}):
    ref = weakref.ref(obj)
    text = repr(ref)
    print(addr(text), hex(id(ref)) in text, hex(id(obj)) in text)
    proxy = weakref.proxy(obj)
    print(addr(object.__repr__(proxy)) != "", addr(repr(proxy)))
long_name = type("N" * 3000, (), {})()
print(len(addr(repr(weakref.ref(long_name)))))

obj = Plain()
ref, proxy = weakref.ref(obj), weakref.proxy(obj)
del obj
print(addr(repr(ref)), addr(repr(proxy)))


def drop(callback):
    """What the callback's failure prints, its last line."""
    obj = Plain()
    ref = weakref.ref(obj, callback)
    print(ref.__callback__ is callback, end=" ")
    saved, sys.stderr = sys.stderr, io.StringIO()
    try:
        del obj
        text = sys.stderr.getvalue()
    finally:
        sys.stderr = saved
    print(ref() is None, ref.__callback__, text.strip().split("\n")[-1])


for callback in (2, 1.5, float("nan"), None, "x", [1], lambda ref: 1 / 0):
    drop(callback)
# The reference goes first: the callback is dropped, not called.
obj = Plain()
ref = weakref.ref(obj, 2)
del ref
print("done")
