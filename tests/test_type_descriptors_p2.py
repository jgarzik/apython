# Class-level descriptors, slot wrappers, and __module__ parity across core
# and stdlib builtin types.

import _io
import array
import functools
import re
import sqlite3
import struct
import types
import weakref

# 1. UnicodeDecodeError / UnicodeEncodeError / UnicodeTranslateError
for cls in (UnicodeDecodeError, UnicodeEncodeError, UnicodeTranslateError):
    for attr in ("encoding", "object", "start", "end", "reason"):
        assert attr in cls.__dict__, (cls, attr)
e_dec = UnicodeDecodeError("utf-8", b"\xff", 0, 1, "bad")
assert UnicodeDecodeError.encoding.__get__(e_dec) == "utf-8"
assert UnicodeDecodeError.object.__get__(e_dec) == b"\xff"
assert UnicodeDecodeError.start.__get__(e_dec) == 0
assert UnicodeDecodeError.end.__get__(e_dec) == 1
assert UnicodeDecodeError.reason.__get__(e_dec) == "bad"
UnicodeDecodeError.reason.__set__(e_dec, "updated")
assert e_dec.reason == "updated"
e_enc = UnicodeEncodeError("ascii", "\u2603", 0, 1, "enc")
assert UnicodeEncodeError.encoding.__get__(e_enc) == "ascii"
e_tr = UnicodeTranslateError("\u2603", 0, 1, "tr")
assert UnicodeTranslateError.object.__get__(e_tr) == "\u2603"
print("unicode errors: ok")

# 2. array.array
assert "typecode" in array.array.__dict__
assert "itemsize" in array.array.__dict__
assert array.array.__dict__["__module__"] == "array"
a = array.array("i", [1, 2])
assert array.array.typecode.__get__(a) == "i"
assert array.array.itemsize.__get__(a) == a.itemsize
print("array: ok")

# 3. classmethod / staticmethod __dict__
assert "__dict__" in classmethod.__dict__
assert "__dict__" in staticmethod.__dict__
cm = classmethod(lambda cls: 1)
cm.tag = 11
assert classmethod.__dict__["__dict__"].__get__(cm)["tag"] == 11
sm = staticmethod(lambda: 2)
sm.tag = 22
assert staticmethod.__dict__["__dict__"].__get__(sm)["tag"] == 22
print("cm/sm __dict__: ok")

# 4. types.ModuleType __annotations__ and __dict__
assert "__annotations__" in types.ModuleType.__dict__
assert "__dict__" in types.ModuleType.__dict__
m = types.ModuleType("demo_mod")
ann = types.ModuleType.__dict__["__annotations__"].__get__(m)
assert ann == {}
types.ModuleType.__dict__["__annotations__"].__set__(m, {"x": int})
assert m.__annotations__ == {"x": int}
assert types.ModuleType.__dict__["__dict__"].__get__(m) is m.__dict__
print("ModuleType: ok")

# 5. types.GenericAlias __call__, __instancecheck__, __subclasscheck__
for attr in ("__call__", "__instancecheck__", "__subclasscheck__"):
    assert attr in types.GenericAlias.__dict__, attr
ga = list[int]
assert types.GenericAlias.__dict__["__call__"](ga, (1, 2)) == [1, 2]
for attr in ("__instancecheck__", "__subclasscheck__"):
    try:
        types.GenericAlias.__dict__[attr](ga, list)
        assert False, attr
    except TypeError:
        pass
print("GenericAlias: ok")

# 6. functools.partial __call__ and __module__
assert "__call__" in functools.partial.__dict__
assert functools.partial.__dict__["__module__"] == "functools"
p = functools.partial(int, base=16)
assert functools.partial.__dict__["__call__"](p, "ff") == 255
print("partial: ok")

# 7. weakref.ref __callback__
assert "__callback__" in weakref.ref.__dict__


class Obj:
    pass


o = Obj()
cb = lambda r: None
wr = weakref.ref(o, cb)
assert weakref.ref.__dict__["__callback__"].__get__(wr) is cb
print("weakref.ref.__callback__: ok")

# 8. generator / coroutine / async_generator __del__
closed = []


def gen_fn():
    try:
        yield 1
    finally:
        closed.append("gen")


g = gen_fn()
assert "__del__" in type(g).__dict__
next(g)
g.__del__()
assert closed == ["gen"]


async def coro_fn():
    return 1


c = coro_fn()
assert "__del__" in type(c).__dict__
c.close()
c.__del__()


async def agen_fn():
    yield 1


ag = agen_fn()
assert "__del__" in type(ag).__dict__
ag.__del__()
print("gen/coro/agen __del__: ok")

# 9. _io _finalizing
for cls in (_io.FileIO, _io.BufferedReader, _io.BufferedWriter, _io.BufferedRandom, _io.TextIOWrapper):
    assert "_finalizing" in cls.__dict__, cls
f = _io.FileIO("/dev/null", "r")
assert f._finalizing is False
f._finalizing = True
assert f._finalizing is True
try:
    f._finalizing = 1
    assert False
except TypeError:
    pass
f._finalizing = False
f.close()
print("_io _finalizing: ok")

# 10. sqlite3.Connection.{row_factory,text_factory} and Cursor.row_factory
assert "row_factory" in sqlite3.Connection.__dict__
assert "text_factory" in sqlite3.Connection.__dict__
assert "row_factory" in sqlite3.Cursor.__dict__
con = sqlite3.connect(":memory:")
assert con.row_factory is None
assert con.text_factory is str
cur = con.cursor()
assert cur.row_factory is None
con.row_factory = sqlite3.Row
assert sqlite3.Connection.row_factory.__get__(con) is sqlite3.Row
con.close()
print("sqlite3 factories: ok")

# 11. __module__ on re.Pattern, re.Match, struct.Struct
assert re.Pattern.__dict__["__module__"] == "re"
assert re.Match.__dict__["__module__"] == "re"
assert struct.Struct.__dict__["__module__"] == "_struct"
print("modules: ok")
