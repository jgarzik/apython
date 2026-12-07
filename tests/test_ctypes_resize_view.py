# memoryview() over resized ctypes objects and 0-itemsize ctypes arrays must
# expose the resized nbytes with original shape/itemsize and support byte casts,
# readinto(), indexing, and iteration without division-by-zero or bounds errors.

import ctypes
import io


class EmptyStruct(ctypes.Structure):
    pass


# 1. Resized 0-byte struct (the byteslike() pattern used by test_io)
obj = EmptyStruct()
mv0 = memoryview(obj)
print("empty0:", mv0.format, mv0.itemsize, mv0.shape, mv0.nbytes, mv0.tobytes())

ctypes.resize(obj, 5)
mv1 = memoryview(obj)
print("empty5:", mv1.format, mv1.itemsize, mv1.shape, mv1.nbytes, mv1.tobytes())
mv1.cast("B")[:] = b"hello"
print("empty5_after:", mv1.tobytes(), mv1.cast("B").tobytes())

buf = EmptyStruct()
ctypes.resize(buf, 5)
n = io.BytesIO(b"world").readinto(buf)
print("readinto:", n, memoryview(buf).tobytes())

# 2. Resized 1-D array (nbytes > shape[0] * itemsize)
arr = (ctypes.c_char * 2)(b"a", b"b")
ctypes.resize(arr, 5)
mv2 = memoryview(arr)
print("arr5:", mv2.format, mv2.itemsize, mv2.shape, mv2.nbytes, len(mv2),
      len(mv2.cast("B")), mv2.tobytes())

# 3. 1-D array of 0-itemsize struct (original and resized)
earr = (EmptyStruct * 3)()
mv3 = memoryview(earr)
print("earr0:", mv3.format, mv3.itemsize, mv3.shape, mv3.nbytes, len(mv3),
      mv3.tobytes(), list(mv3), mv3.tolist(), mv3[0])

ctypes.resize(earr, 5)
mv4 = memoryview(earr)
print("earr5:", mv4.format, mv4.itemsize, mv4.shape, mv4.nbytes, len(mv4),
      mv4.tobytes(), len(mv4.cast("B")), list(mv4), mv4.tolist())

# 4. Unsigned 32-bit ('I') decode regression check
u32_mv = memoryview(bytearray(b"\x01\x02\x03\x04")).cast("I")
print("u32:", hex(u32_mv[0]), list(u32_mv))
