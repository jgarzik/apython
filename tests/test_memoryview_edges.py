import array

# 1. Ordering comparisons on memoryview must raise TypeError (NotImplemented)
for src in (b"abcdef", bytearray(b"abcdef"), array.array("B", b"abcdef")):
    m = memoryview(src)
    for other in (m, b"abcdef"):
        for op in (lambda: m < other, lambda: m <= other,
                   lambda: m > other, lambda: m >= other):
            try:
                op()
            except TypeError:
                pass
            else:
                raise AssertionError("expected TypeError for memoryview ordering")

# 2. Released memoryview attributes (including ndim, contiguous, suboffsets) raise ValueError
m = memoryview(bytearray(b"abcdef"))
m.release()
for attr in ("format", "itemsize", "ndim", "readonly", "shape", "strides",
             "suboffsets", "nbytes", "c_contiguous", "f_contiguous", "contiguous"):
    try:
        getattr(m, attr)
    except ValueError as e:
        assert "released" in str(e), (attr, str(e))
    else:
        raise AssertionError(f"released memoryview.{attr} did not raise ValueError")

# 3. Multidimensional slice tuple assignment raises NotImplementedError
m = memoryview(bytearray(b"abcdef"))
try:
    m[slice(0, 1, 1), slice(0, 1, 2)] = b"a"
except NotImplementedError:
    pass
else:
    raise AssertionError("expected NotImplementedError for multi-slice assignment")

# 4. Custom __index__ object in memoryview.__getitem__ (including releasing view)
m = memoryview(bytearray(b"abcdef"))
class MyIdx:
    def __index__(self):
        return 2
assert m[MyIdx()] == ord("c")

m2 = memoryview(bytearray(b"abcdef"))
class ReleasingIdx:
    def __index__(self):
        m2.release()
        return 2
try:
    _ = m2[ReleasingIdx()]
except ValueError as e:
    assert "released" in str(e), str(e)
else:
    raise AssertionError("expected ValueError when __index__ releases memoryview")

print("OK")
