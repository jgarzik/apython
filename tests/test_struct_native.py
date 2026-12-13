import collections.abc
import gc
import math
import struct
import threading
import weakref

# 1. Immutable native types + weakrefable Struct
Struct = struct.Struct
unpack_iter_type = type(struct.iter_unpack("b", b"x"))
for cls in (Struct, unpack_iter_type):
    try:
        cls.extra_attr = 1
    except TypeError:
        pass
    else:
        raise AssertionError(f"{cls} should be immutable")

s0 = Struct("<iqd")
wr = weakref.ref(s0)
assert wr() is s0
del s0
gc.collect()
assert wr() is None

# 2. Subclassing, GC cycles, re-init, and uninitialized Struct
class SubStruct(Struct):
    def __init__(self, fmt="<H", tag=None):
        super().__init__(fmt)
        self.tag = tag

sub = SubStruct(">h", tag="ok")
assert sub.pack(12345) == b"\x30\x39"
assert sub.format == ">h" and sub.size == 2 and sub.tag == "ok"
sub.self_ref = sub  # cycle through subclass __dict__
wr_sub = weakref.ref(sub)
del sub
gc.collect()
assert wr_sub() is None

uninit = Struct.__new__(Struct)
assert uninit.size == -1 and uninit.format == ""
for fn in (lambda: uninit.pack(), lambda: uninit.unpack(b"")):
    try:
        fn()
    except struct.error:
        pass
    else:
        raise AssertionError("uninitialized Struct should raise struct.error")

# 3. Trailing 0-count alignment in native mode
assert struct.calcsize("b0i") == 4
assert struct.calcsize("b0l") == 8
assert struct.calcsize("=b0i") == 1
assert struct.pack("b0i", 7) == b"\x07\x00\x00\x00"

# 4. IEEE-754 binary16 ('e') exact round-to-nearest-even, subnormals, signed zero, Inf, NaN
for val, expected in [
    (0.0, 0.0),
    (-0.0, -0.0),
    (1.0, 1.0),
    (-1.0, -1.0),
    (65504.0, 65504.0),
    (-65504.0, -65504.0),
    (2.0 ** -14, 2.0 ** -14),
    (2.0 ** -15, 2.0 ** -15),
    (2.0 ** -24, 2.0 ** -24),
    (2.0 ** -25, 0.0),
    (2.0 ** -24 * 1.5, 2.0 ** -23),  # tie rounds to even
    (2.0 ** -24 * 2.5, 2.0 ** -23),  # tie rounds to even
    (2.0 ** -24 * 3.5, 2.0 ** -22),  # tie rounds to even
    (float("inf"), float("inf")),
    (float("-inf"), float("-inf")),
]:
    for order in ("<e", ">e"):
        packed = struct.pack(order, val)
        unpacked = struct.unpack(order, packed)[0]
        assert unpacked == expected, (order, val, unpacked, expected)
        assert math.copysign(1.0, unpacked) == math.copysign(1.0, val)

for order in ("<e", ">e"):
    p_nan = struct.pack(order, float("nan"))
    assert math.isnan(struct.unpack(order, p_nan)[0])
    try:
        struct.pack(order, 65520.0)
    except OverflowError:
        pass
    else:
        raise AssertionError("expected OverflowError for e overflow")

# 5. Float32 ('f') finite overflow vs Inf
assert struct.unpack("<f", struct.pack("<f", float("inf")))[0] == float("inf")
try:
    struct.pack("<f", 3.5e38)
except OverflowError:
    pass
else:
    raise AssertionError("expected OverflowError for f overflow")

# 6. Buffer errors: readonly TypeError vs non-contiguous BufferError
try:
    struct.pack_into("<i", b"\x00\x00\x00\x00", 0, 1)
except TypeError:
    pass
else:
    raise AssertionError("pack_into on bytes should raise TypeError")

noncontig = memoryview(bytearray(16))[::2]
try:
    struct.pack_into("<i", noncontig, 0, 1)
except TypeError:
    pass
else:
    raise AssertionError("pack_into on non-contiguous view should raise TypeError")

# 7. unpack_from keywords, unpack_iterator ABC, and exact no-kwargs messages
for fn, args, expected in [
    (struct.pack, (), "_struct.pack() takes no keyword arguments"),
    (struct.pack_into, (), "_struct.pack_into() takes no keyword arguments"),
    (Struct.pack, (Struct(""),), "Struct.pack() takes no keyword arguments"),
    (Struct.pack_into, (Struct(""),), "Struct.pack_into() takes no keyword arguments"),
]:
    try:
        fn(*args, x=1)
    except TypeError as e:
        assert str(e) == expected, (fn, str(e), expected)
    else:
        raise AssertionError(f"{fn} should reject kwargs")

buf = struct.pack("<ii", 11, 22)
assert struct.unpack_from("<i", buffer=buf, offset=4) == (22,)
assert Struct("<i").unpack_from(buffer=buf, offset=4) == (22,)
it = struct.iter_unpack("<i", buf)
assert isinstance(it, collections.abc.Iterator)
assert list(it) == [(11,), (22,)]

# 8. Concurrent format cache + _clearcache thread safety
errors = []
def worker(tid):
    try:
        for i in range(60):
            fmt = f"<{1 + (i % 5)}i"
            data = struct.pack(fmt, *range(1 + (i % 5)))
            out = struct.unpack(fmt, data)
            assert out == tuple(range(1 + (i % 5)))
            if i % 20 == 0 and tid == 0:
                struct._clearcache()
    except Exception as e:
        errors.append(e)

threads = [threading.Thread(target=worker, args=(t,)) for t in range(4)]
for t in threads:
    t.start()
for t in threads:
    t.join()
assert not errors, errors

print("OK")
