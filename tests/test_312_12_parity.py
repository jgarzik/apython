# Differential regression test for CPython 3.12.12 parity fixes:
# - init_dunder_cstr / new_dunder_cstr in .rodata (object.__new__ / object.__init__)
# - bytes/bytearray %i coercion message matches %d (gh-130928)
# - contextvars.ContextVar rejects unhashable str subclasses (gh-132002)
# - sqlite3.Row[key] when description is None includes key name (3.12.10+)

import contextvars
import fractions
import sqlite3
import sys


class OnlyNew:
    def __new__(cls, foo):
        return object.__new__(cls)


object.__init__(OnlyNew(3), 5)
print("OnlyNew init extra ok")

r = fractions.Fraction(7, 3)
r.__init__(2, 15)
print("Fraction immutable:", r.numerator, r.denominator)


class BothNewInit:
    def __new__(cls, *args, **kwargs):
        return super().__new__(cls, *args, **kwargs)

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)


for label, fn in (
    ("call", lambda: BothNewInit(42)),
    ("cls_new", lambda: BothNewInit.__new__(BothNewInit, 42)),
    ("obj_new", lambda: object.__new__(BothNewInit, 42)),
):
    try:
        fn()
    except TypeError as e:
        print(label, str(e))

for fmt in (b"%i", bytearray(b"%i"), "%i"):
    try:
        fmt % 2j
    except TypeError as e:
        print(type(fmt).__name__, str(e))


class UnhashableStr(str):
    def __eq__(self, other):
        return False


try:
    contextvars.ContextVar(UnhashableStr("x"))
except TypeError as e:
    print("ContextVar unhashable:", "unhashable type" in str(e))

cu = sqlite3.connect(":memory:").cursor()
row = sqlite3.Row(cu, ())
try:
    row["nokey"]
except IndexError as e:
    if sys.version_info >= (3, 12, 10):
        assert "nokey" in str(e), str(e)
    print("Row IndexError ok")
