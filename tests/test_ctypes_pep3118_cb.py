# 1. ctypes callback reference cycles must be collected in a single gc.collect().
# 2. memoryview() over ctypes objects must expose PEP 3118 format, shape,
#    itemsize, readonly=False, and nbytes matching CPython.

import ctypes
from ctypes import (
    BigEndianStructure,
    CFUNCTYPE,
    LittleEndianStructure,
    POINTER,
    Structure,
    Union,
    c_bool,
    c_byte,
    c_char,
    c_double,
    c_float,
    c_int,
    c_long,
    c_short,
    c_ubyte,
    c_uint,
    c_uint64,
    py_object,
    sizeof,
)
import gc

# 1. Callback cycle collection (issue 7959)
proto = CFUNCTYPE(None)


class Holder:
    def func(self):
        pass

    def __init__(self):
        self.v = proto(self.func)


for _ in range(16):
    Holder()
gc.collect()
live = [o for o in gc.get_objects() if isinstance(o, Holder)]
print("live_holders:", len(live))

# 2. PEP 3118 buffer metadata across ctypes kinds
class Point(Structure):
    _fields_ = [("x", c_long), ("y", c_long)]


class PackedPointMidPad(Structure):
    _pack_ = 2
    _fields_ = [("x", c_byte), ("y", c_uint64)]


class PointEndPad(Structure):
    _fields_ = [("x", c_uint), ("y", c_byte)]


class EmptyStruct(Structure):
    _fields_ = []


class AUnion(Union):
    _fields_ = [("a", c_int)]


class StructWithArrays(Structure):
    _fields_ = [("x", c_long * 3 * 2), ("y", Point * 4)]


class BEPoint(BigEndianStructure):
    _fields_ = [("x", c_long), ("y", c_long)]


class LEPoint(LittleEndianStructure):
    _fields_ = [("x", c_long), ("y", c_long)]


class Incomplete(Structure):
    pass


class Complete(Structure):
    pass


PComplete = POINTER(Complete)
Complete._fields_ = [("a", c_long)]

CASES = [
    ("c_char", c_char),
    ("c_byte", c_byte),
    ("c_ubyte", c_ubyte),
    ("c_int", c_int),
    ("c_long", c_long),
    ("c_double", c_double),
    ("c_bool", c_bool),
    ("py_object", py_object),
    ("ptr_byte", POINTER(c_byte)),
    ("ptr_ptr_long", POINTER(POINTER(c_long))),
    ("arr_3d", c_float * 4 * 3 * 2),
    ("arr_zero", c_float * 4 * 0 * 2),
    ("ptr_arr", POINTER(c_short * 2)),
    ("Point", Point),
    ("PackedMid", PackedPointMidPad),
    ("EndPad", PointEndPad),
    ("EmptyStruct", EmptyStruct),
    ("AUnion", AUnion),
    ("StructWithArrays", StructWithArrays),
    ("StructWithArrays_arr", StructWithArrays * 3),
    ("Incomplete", Incomplete),
    ("PIncomplete", POINTER(Incomplete)),
    ("Complete", Complete),
    ("PComplete", PComplete),
    ("BEPoint", BEPoint),
    ("LEPoint_arr", LEPoint * 1),
    ("PBEPoint", POINTER(BEPoint)),
    ("CFUNCTYPE", CFUNCTYPE(None)),
]

for label, tp in CASES:
    v = memoryview(tp())
    try:
        lv = len(v)
    except TypeError:
        lv = "TypeError"
    print(label, v.format, v.itemsize, v.shape, lv, v.readonly, len(v.tobytes()))
