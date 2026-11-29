"""Differential tests for Batch 2 Unlocker 6:
- memoryview over bytes/bytearray subclasses
- PEP 688 __buffer__ on bytes, bytearray, memoryview, array, PickleBuffer
- memoryview.cast('e') / '@e' half-float IEEE 754 binary16 + cached hash after release
- FileIO.readinto(array) / BytesIO.readinto(array)
- struct fixes (array pack_into, .format str, NUL, 0p, neg offset, iter_unpack length_hint)
- global class/def inside function __qualname__ (no <locals>)
- unpicklable builtin types raising TypeError + map/filter/zip/enumerate pickling
"""

import array
import inspect
import io
import math
import os
import pickle
import struct
import sys
import tempfile
import types

# 1. memoryview over bytes/bytearray subclasses
class MyBytes(bytes):
    pass

class MyByteArray(bytearray):
    pass

mb = MyBytes(b"hello")
mv_b = memoryview(mb)
assert mv_b.readonly is True
assert mv_b.tobytes() == b"hello"
mv_b.release()

mba = MyByteArray(b"world")
mv_ba = memoryview(mba)
assert mv_ba.readonly is False
mv_ba[0] = ord("W")
assert bytes(mba) == b"World"
mv_ba.release()
print("sub_mv_ok")

# 2. PEP 688 __buffer__ on builtin types & PickleBuffer
BF = inspect.BufferFlags
for obj, ro in [
    (b"abc", True),
    (bytearray(b"abc"), False),
    (memoryview(b"abc"), True),
    (array.array("B", b"abc"), False),
]:
    v = obj.__buffer__(BF.SIMPLE)
    assert isinstance(v, memoryview) and bytes(v) == b"abc"
    v.release()
    if ro:
        try:
            obj.__buffer__(BF.WRITABLE)
            assert False, f"expected BufferError for {type(obj)}"
        except BufferError:
            pass

pb = pickle.PickleBuffer(bytearray(b"hello"))
assert bytes(pb) == b"hello"
with memoryview(pb) as v:
    assert v.tobytes() == b"hello"
    assert not v.readonly
pb.release()
try:
    memoryview(pb)
    assert False, "expected ValueError on released PickleBuffer"
except ValueError:
    pass
pb_ro = pickle.PickleBuffer(b"xyz")
try:
    pb_ro.__buffer__(BF.WRITABLE)
    assert False, "expected BufferError"
except BufferError:
    pass
print("pep688_ok")

# 3. memoryview half-float 'e' and '@e' + cached hash after release + overlapping slice
vals = [0.0, -0.0, 1.0, -1.5, 65504.0, 2**-24, float("inf"), float("-inf")]
raw = struct.pack(f"@{len(vals)}e", *vals)
mv_e = memoryview(bytearray(raw)).cast("e")
assert mv_e.format == "e" and mv_e.itemsize == 2 and len(mv_e) == len(vals)
for got, exp in zip(mv_e.tolist(), vals):
    assert got == exp and math.copysign(1.0, got) == math.copysign(1.0, exp), (got, exp)
mv_e[2] = 3.5
assert mv_e[2] == 3.5
mv_ae = memoryview(b"\x00\x3c").cast("@e")
assert mv_ae[0] == 1.0
# NaN roundtrip
mv_nan = memoryview(bytearray(2)).cast("e")
mv_nan[0] = float("nan")
assert math.isnan(mv_nan[0])

# Cached hash survives release()
m_h = memoryview(b"hashme")
h1 = hash(m_h)
m_h.release()
assert hash(m_h) == h1

# Overlapping slice write on array memoryview
a = array.array("i", [97, 98, 99, 100, 101, 102])
m_a = memoryview(a)
m_a[2:5] = m_a[0:3]
assert list(a) == [97, 98, 97, 98, 99, 102], list(a)
m_a.release()
print("mv_extra_ok")

# 4. FileIO.readinto(array) and BytesIO.readinto(array)
bio = io.BytesIO(b"ABCD")
arr = array.array("b", [0, 0, 0, 0])
assert bio.readinto(arr) == 4
assert arr.tobytes() == b"ABCD"

with tempfile.NamedTemporaryFile() as tf:
    tf.write(b"WXYZ")
    tf.flush()
    fio = io.FileIO(tf.name, "rb")
    arr2 = array.array("b", [0, 0, 0, 0])
    assert fio.readinto(arr2) == 4
    assert arr2.tobytes() == b"WXYZ"
    fio.close()
print("readinto_ok")

# 5. struct fixes
s = struct.Struct(b"=i2H")
assert s.format == "=i2H" and isinstance(s.format, str)
arr3 = array.array("b", [0] * 10)
struct.pack_into("<I", arr3, 2, 0x04030201)
assert arr3.tobytes()[2:6] == b"\x01\x02\x03\x04"
try:
    struct.pack_into("<I", bytearray(10), -2, 1)
    assert False
except struct.error as e:
    assert "no space to pack 4 bytes at offset -2" in str(e), str(e)
try:
    struct.Struct("i\x00i")
    assert False
except struct.error as e:
    assert "embedded null character" in str(e), str(e)
assert struct.pack("0p", b"abc") == b""
assert struct.pack("1p", b"abc") == b"\x00"
assert struct.unpack("1p", b"\x05") == (b"",)
assert struct.pack("4p", b"abc") == b"\x03abc"
assert struct.unpack("4p", b"\x03abc") == (b"abc",)
try:
    struct.calcsize(f"{sys.maxsize + 1}B")
    assert False
except struct.error:
    pass
it = struct.iter_unpack("<H", b"\x01\x00\x02\x00\x03\x00")
assert it.__length_hint__() == 3
assert next(it) == (1,)
assert it.__length_hint__() == 2
try:
    struct.iter_unpack("<H", b"\x01")
    assert False
except struct.error:
    pass
print("struct_ok")

# 6. global class/def inside function __qualname__
def make_global_cls():
    global _Batch2GlobalCls
    class _Batch2GlobalCls(tuple):
        @staticmethod
        def sm():
            return 1
        @classmethod
        def cm(cls):
            return cls.__name__
        def im(self):
            return len(self)
        class Nested(str):
            pass

make_global_cls()
assert _Batch2GlobalCls.__qualname__ == "_Batch2GlobalCls", _Batch2GlobalCls.__qualname__
assert _Batch2GlobalCls.sm.__qualname__ == "_Batch2GlobalCls.sm", _Batch2GlobalCls.sm.__qualname__
assert _Batch2GlobalCls.Nested.__qualname__ == "_Batch2GlobalCls.Nested"
for p in range(pickle.HIGHEST_PROTOCOL + 1):
    assert pickle.loads(pickle.dumps(_Batch2GlobalCls.sm, p))() == 1
    assert pickle.loads(pickle.dumps(_Batch2GlobalCls.cm, p))() == "_Batch2GlobalCls"
    assert pickle.loads(pickle.dumps(_Batch2GlobalCls([1, 2]).im, p))() == 2
    assert pickle.loads(pickle.dumps(_Batch2GlobalCls([1, 2, 2]).count, p))(2) == 2
print("qualname_ok")

# 7. Unpicklable builtin types raise TypeError + map/filter/zip/enumerate pickle
unpicklables = [
    staticmethod(len),
    classmethod(len),
    bytearray.__dict__["maketrans"],
    dict.__dict__["fromkeys"],
    memoryview(b"a"),
    (lambda: None).__code__,
    sys._getframe(),
    (x for x in ()),
    types.MappingProxyType({}),
    sys,
    property(),
]
for obj in unpicklables:
    for p in range(pickle.HIGHEST_PROTOCOL + 1):
        try:
            pickle.dumps(obj, p)
            assert False, f"expected TypeError for {type(obj)} proto={p}"
        except TypeError:
            pass

for p in range(pickle.HIGHEST_PROTOCOL + 1):
    assert list(pickle.loads(pickle.dumps(map(int, ["1", "2"]), p))) == [1, 2]
    assert list(pickle.loads(pickle.dumps(filter(None, [0, 1, 2]), p))) == [1, 2]
    assert list(pickle.loads(pickle.dumps(zip([1, 2], [3, 4]), p))) == [(1, 3), (2, 4)]
    assert list(pickle.loads(pickle.dumps(enumerate(["a", "b"], 5), p))) == [(5, "a"), (6, "b")]
print("pickle_types_ok")
print("ALL_OK")
