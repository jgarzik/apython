# Public memoryview behavior skipped by CPython's test_buffer.TestBufferProtocol
# when _testbuffer.ndarray is unavailable: casts, assignment, multidimensional
# views, comparisons, hashing, serialization, release, and __buffer__ flags.

import array
import ctypes
import io
import struct
import sys


def assert_raises(exc_type, fn, *args, **kwargs):
    try:
        fn(*args, **kwargs)
    except exc_type as exc:
        return exc
    except Exception as exc:
        raise AssertionError(
            f"expected {exc_type.__name__}, got {type(exc).__name__}: {exc}"
        ) from exc
    raise AssertionError(f"expected {exc_type.__name__}, no exception raised")


def test_construction_and_attributes():
    for src, readonly in ((b"abcdef", True), (bytearray(b"abcdef"), False)):
        m = memoryview(src)
        m2 = memoryview(m)
        for v in (m, m2):
            assert v.obj is src
            assert v.itemsize == 1
            assert v.format == "B"
            assert v.readonly is readonly
            assert v.ndim == 1
            assert v.shape == (6,)
            assert v.strides == (1,)
            assert v.suboffsets == ()
            assert v.nbytes == 6
            assert v.c_contiguous is True
            assert v.f_contiguous is True
            assert v.contiguous is True
        m2.release()
        m.release()

    assert_raises(TypeError, memoryview, b"9", "x")
    assert_raises(TypeError, memoryview, {})


def test_cast_zero_shape_and_empty():
    # Empty 1D view can be cast to any single-char native format without shape.
    for fmt in ("c", "b", "B", "?", "h", "H", "i", "I", "l", "L",
                "q", "Q", "n", "N", "f", "d", "P", "@b", "@i", "@d"):
        m = memoryview(b"").cast(fmt)
        assert m.tobytes() == b"", fmt
        assert m.tolist() == [], fmt
        assert m.shape == (0,), fmt
        assert m.ndim == 1, fmt
        m.release()

    # Empty view cannot be cast to multidimensional zero shapes.
    for shape in ((0, 3, 3), (3, 0, 3), (3, 3, 0)):
        assert_raises(TypeError, memoryview(b"").cast, "B", shape=shape)


def test_cast_invalid():
    # Non-byte to non-byte cast is refused.
    for sfmt in ("h", "i", "l", "q", "f", "d", "@i"):
        for dfmt in ("h", "i", "l", "q", "f", "d", "@h"):
            m = memoryview(bytes(32)).cast(sfmt)
            assert_raises(TypeError, m.cast, dfmt)
            m.release()

    m = memoryview(bytes(120))
    assert_raises(TypeError, m.cast)
    assert_raises(TypeError, m.cast, "B", (120,), 3)
    assert_raises(TypeError, m.cast, {})

    for bad_fmt in ("", "X", "@X", "@XY", "=B", "!L", "<P", ">l", "BI", "xBI"):
        assert_raises(ValueError, m.cast, bad_fmt)

    # Invalid shape types and elements.
    assert_raises(TypeError, m.cast, "B", shape={})
    assert_raises(OverflowError, m.cast, "B", shape=[2**64])
    assert_raises(ValueError, m.cast, "B", shape=[-1])
    assert_raises(ValueError, m.cast, "B", shape=[2, 3, 4, 5, -1])
    assert_raises(ValueError, m.cast, "B", shape=[2, 3, 4, 5, 0])
    assert_raises(TypeError, m.cast, "B", shape=[2, 3, 4, 5, "x"])

    # ND -> ND cast is refused.
    m_nd = m.cast("B", shape=[2, 3, 4, 5])
    assert_raises(TypeError, m_nd.cast, "B", shape=[5, 4, 3, 2])
    assert_raises(TypeError, m_nd.cast, "I", shape=[2, 3, 5])
    m_nd.release()

    # ndim > 64 is refused.
    m128 = memoryview(bytes(128))
    assert_raises(ValueError, m128.cast, "B", [1] * 128)

    # Length mismatch and product overflow.
    m1155 = memoryview(bytes(3 * 5 * 7 * 11))
    assert_raises(TypeError, m1155.cast, "I", shape=[2, 3, 4, 5])
    assert_raises(TypeError, m1155.cast, "B", shape=[2, 3, 4, 5])
    m128_i = memoryview(bytes(512)).cast("I")
    assert_raises(TypeError, m128_i.cast, "B",
                  [7, 7, 73, 127, 337, 92737, 649657])
    assert_raises(ValueError, m128_i.cast, "B",
                  [2**20, 2**20, 2**10, 2**10, 2**3])
    assert_raises(ValueError, m128.cast, "I",
                  [2**20, 2**20, 2**10, 2**10, 2**1])
    m128_i.release()
    m128.release()
    m1155.release()
    m.release()


def test_cast_roundtrip_and_nd():
    # 0D <-> 1D casts.
    src = struct.pack("I", 9)
    m0 = memoryview(src).cast("I", shape=())
    assert m0.ndim == 0
    assert m0.shape == ()
    assert m0.strides == ()
    assert m0.tolist() == 9
    assert m0.c_contiguous is True
    assert m0.f_contiguous is True
    m1 = m0.cast("B")
    assert m1.ndim == 1
    assert m1.shape == (struct.calcsize("I"),)
    assert m1.strides == (1,)
    assert m1.tobytes() == src
    m1.release()
    m0.release()

    # array.array roundtrip through B, b, c.
    samples = [
        ("b", [-5, -1, 0, 1, 127]),
        ("B", [0, 1, 127, 128, 255]),
        ("h", [-32000, -1, 0, 1, 32000]),
        ("H", [0, 1, 32768, 65535]),
        ("i", [-100000, -1, 0, 1, 100000]),
        ("I", [0, 1, 2**31, 2**32 - 1]),
        ("l", [-100000, 0, 100000]),
        ("L", [0, 1, 2**32]),
        ("q", [-(2**62), -1, 0, 1, 2**62]),
        ("Q", [0, 1, 2**63, 2**64 - 1]),
        ("f", [-1.5, 0.0, 2.25]),
        ("d", [-1.5, 0.0, 2.25, 1e100]),
    ]
    for fmt, vals in samples:
        a = array.array(fmt, vals)
        m = memoryview(a)
        for bfmt in ("B", "b", "c"):
            mb = m.cast(bfmt)
            assert mb.format == bfmt
            assert mb.itemsize == 1
            assert mb.readonly is False
            back = mb.cast(fmt)
            assert back == a
            assert back.tolist() == a.tolist()
            back.release()
            mb.release()
        m.release()

    # 1D -> ND -> 1D across shapes and @-prefixed formats.
    raw = bytearray(range(48))
    m = memoryview(raw)
    for fmt, shape in (
        ("B", (2, 3, 8)),
        ("@b", (4, 12)),
        ("h", (2, 3, 4)),
        ("@i", (3, 4)),
        ("d", (2, 3)),
    ):
        nd = m.cast(fmt, shape=shape)
        assert nd.format == fmt
        assert nd.shape == shape
        assert nd.ndim == len(shape)
        assert nd.c_contiguous is True
        assert nd.tobytes("C") == bytes(raw)
        back = nd.cast("B")
        assert back.shape == (48,)
        assert back.tobytes() == bytes(raw)
        back.release()
        nd.release()
    m.release()

    # ctypes struct & scalar cast to byte views.
    class BEPoint(ctypes.BigEndianStructure):
        _fields_ = [("x", ctypes.c_long), ("y", ctypes.c_double)]

    point = BEPoint(100, 200.1)
    mp = memoryview(point)
    mp_b = mp.cast("B")
    assert mp_b.itemsize == 1
    assert mp_b.readonly is False
    assert mp_b.ndim == 1
    assert mp_b.shape == (mp_b.nbytes,)
    assert mp_b.strides == (1,)
    assert mp_b.suboffsets == ()
    assert mp.tobytes() == bytes(point)
    mp_b.release()
    mp.release()

    x = ctypes.c_double(1.2)
    mx = memoryview(x)
    mx_c = mx.cast("c")
    assert mx_c.itemsize == 1
    assert mx_c.readonly is False
    assert mx_c.shape == (mx_c.nbytes,)
    mx_c.release()
    mx.release()


def test_indexing_and_sequence():
    # 0D indexing & sequence containment.
    b8 = bytearray(struct.pack("d", 12.5))
    m0 = memoryview(b8).cast("d", shape=())
    assert m0[()] == 12.5
    assert m0[...] == m0
    assert_raises(TypeError, m0.__getitem__, 0)
    assert_raises(TypeError, lambda: 12.5 in m0)

    # 0D assignment.
    m0[()] = 22.5
    assert m0[()] == 22.5
    m0[...] = 23.5
    assert m0[()] == 23.5
    assert_raises(TypeError, m0.__setitem__, 0, 24.5)
    m0.release()

    # 1D float inf containment.
    for fmt in ("d", "f"):
        inf = float("inf")
        a = array.array(fmt, [1.0, inf, 3.0])
        m = memoryview(a)
        assert 1.0 in m
        assert inf in m
        assert 3.0 in m
        m.release()

    # 1D index errors.
    m1 = memoryview(bytearray(range(7)))
    assert_raises(IndexError, m1.__getitem__, 2**64)
    assert_raises(TypeError, m1.__getitem__, 2.0)
    assert_raises(TypeError, m1.__getitem__, 0.0)
    assert_raises(IndexError, m1.__getitem__, -8)
    assert_raises(IndexError, m1.__getitem__, 8)
    assert_raises(IndexError, m1.__setitem__, 2**64, 9)
    assert_raises(TypeError, m1.__setitem__, 2.0, 10)
    assert_raises(IndexError, m1.__setitem__, -8, 20)
    assert_raises(IndexError, m1.__setitem__, 8, 25)

    # ND indexing & exact out-of-bounds dimension error messages.
    raw = bytearray(range(12))
    m2 = memoryview(raw).cast("B", shape=(3, 4))
    assert m2[0, 0] == 0
    assert m2[2, 0] == 8
    assert m2[2, 3] == 11
    assert m2[-1, -1] == 11
    assert m2[-3, -4] == 0

    for idx in (3, -4):
        err = assert_raises(IndexError, m2.__getitem__, (idx, 0))
        assert str(err) == "index out of bounds on dimension 1", str(err)
        err = assert_raises(IndexError, m2.__setitem__, (idx, 0), 0)
        assert str(err) == "index out of bounds on dimension 1", str(err)
    for idx in (4, -5):
        err = assert_raises(IndexError, m2.__getitem__, (0, idx))
        assert str(err) == "index out of bounds on dimension 2", str(err)
        err = assert_raises(IndexError, m2.__setitem__, (0, idx), 0)
        assert str(err) == "index out of bounds on dimension 2", str(err)

    assert_raises(IndexError, m2.__getitem__, (2**64, 0))
    assert_raises(IndexError, m2.__getitem__, (0, 2**64))
    assert_raises(TypeError, m2.__getitem__, (0, 0, 0))
    assert_raises(TypeError, m2.__getitem__, (0.0, 0.0))
    assert_raises(NotImplementedError, m2.__getitem__, ())
    assert_raises(NotImplementedError, m2.__getitem__, 0)

    m2[0, 1] = 42
    m2[-1, -1] = 43
    assert m2.tolist() == [[0, 42, 2, 3], [4, 5, 6, 7], [8, 9, 10, 43]]
    assert_raises(IndexError, m2.__setitem__, (2**64, 0), 0)
    assert_raises(IndexError, m2.__setitem__, (0, 2**64), 0)
    assert_raises(TypeError, m2.__setitem__, (0, 0, 0), 0)
    assert_raises(TypeError, m2.__setitem__, (0.0, 0.0), 0)
    assert_raises(NotImplementedError, m2.__setitem__, 0, [2, 3])
    m2.release()
    m1.release()


def test_pack_single_formats_and_errors():
    ranges = {
        "b": (-128, 128),
        "B": (0, 256),
        "h": (-32768, 32768),
        "H": (0, 65536),
        "i": (-(2**31), 2**31),
        "I": (0, 2**32),
        "l": (-(2**63), 2**63),
        "L": (0, 2**64),
        "q": (-(2**63), 2**63),
        "Q": (0, 2**64),
        "n": (-(2**63), 2**63),
        "N": (0, 2**64),
    }
    buf = bytearray(32)
    base = memoryview(buf)

    for fmt, (lo, hi) in ranges.items():
        m = base.cast(fmt)
        m[0] = lo
        assert m[0] == lo, fmt
        m[0] = hi - 1
        assert m[0] == hi - 1, fmt
        assert_raises(ValueError, m.__setitem__, 0, lo - 1)
        assert_raises(ValueError, m.__setitem__, 0, hi)
        assert_raises(TypeError, m.__setitem__, 0, "xyz")
        assert_raises(TypeError, m.__setitem__, 0, 1.5)
        m.release()

    for fmt in ("e", "f", "d"):
        m = base.cast(fmt)
        m[0] = 8
        assert m[0] == 8.0
        m[0] = -2.25
        assert m[0] == -2.25
        assert_raises(TypeError, m.__setitem__, 0, "xyz")
        m.release()

    mp = base.cast("P")
    mp[0] = 0
    assert mp[0] == 0
    mp[0] = 2**64 - 1
    assert mp[0] == 2**64 - 1
    assert_raises(ValueError, mp.__setitem__, 0, 2**64)
    assert_raises(TypeError, mp.__setitem__, 0, "xyz")
    mp.release()

    mc = base.cast("c")
    mc[0] = b"9"
    assert mc[0] == b"9"
    assert_raises(TypeError, mc.__setitem__, 0, 100)
    assert_raises(ValueError, mc.__setitem__, 0, b"\xff\xff")
    assert_raises(ValueError, mc.__setitem__, 0, b"")
    mc.release()

    mb = base.cast("?")
    mb[0] = True
    assert mb[0] is True
    mb[0] = 0
    assert mb[0] is False
    mb[0] = "nonempty"
    assert mb[0] is True
    mb.release()
    base.release()


def test_slice_and_array_assignment():
    m = memoryview(bytearray(range(12)))
    assert_raises(ValueError, m.__getitem__, slice(0, 2, 0))
    assert_raises(ValueError, m.__setitem__, slice(0, 2, 0), bytearray([1, 2]))
    assert_raises(NotImplementedError, m.__getitem__, ())
    assert_raises(NotImplementedError, m.__getitem__, (slice(0, 2, 1), slice(0, 2, 1)))
    assert_raises(NotImplementedError, m.__setitem__,
                  (slice(0, 2, 1), slice(0, 2, 1)), bytearray([1, 2]))
    assert_raises(TypeError, m.__getitem__, (slice(0, 2, 1), {}))
    assert_raises(TypeError, m.__setitem__, (slice(0, 2, 1), {}), bytearray([1, 2]))
    assert_raises(TypeError, m.__setitem__, slice(0, 1, 1), [1])

    # Non-contiguous and self-overlapping slice assignments.
    b1 = bytearray(range(12))
    b2 = bytearray(range(24))
    m1 = memoryview(b1)[::-1]
    m2 = memoryview(b2)[::2]
    m1[2:5] = m2[2:5]
    assert m1.tolist() == [11, 10, 4, 6, 8, 6, 5, 4, 3, 2, 1, 0]
    m1[1:3][::-1] = m2[0:2]
    assert m1[1:3].tolist() == [2, 0]
    before = m1.tolist()
    m1[4:1:-2][::-1] = m1[1:4:2]
    expected = list(before)
    expected[2] = before[1]
    expected[4] = before[3]
    assert m1.tolist() == expected
    m1.release()
    m2.release()
    m.release()

    # Self-reverse overlap and structure/format mismatches on slice assignment.
    mr = memoryview(bytearray(b"abcd"))
    mr[:] = mr[::-1]
    assert mr.tobytes() == b"dcba"
    mr.release()

    mb = memoryview(bytearray(8))
    mi = memoryview(array.array("i", [1, 2]))
    assert_raises(ValueError, mb.__setitem__, slice(0, 8), mi)
    assert_raises(ValueError, mb.__setitem__, slice(0, 8), memoryview(bytes(8)).cast("B", (2, 4)))
    assert_raises(ValueError, mb.__setitem__, slice(0, 4), memoryview(b"abcd").cast("b"))
    assert_raises(ValueError, mi.__setitem__, slice(0, 2), array.array("h", [3, 4]))
    mb[0:4] = memoryview(b"wxyz").cast("@B")
    assert mb[:4].tobytes() == b"wxyz"
    mb.release()
    mi.release()

    # Array slice assignment parity.
    slices = [
        slice(0, 2), slice(1, 4), slice(None, None, 2),
        slice(None, None, -1), slice(3, 0, -1), slice(0, 0),
    ]
    for fmt, items in (("b", [-2, -1, 0, 1]), ("h", [-10, 20, -30, 40]),
                       ("i", [1, 2, 3, 4]), ("d", [1.5, 2.5, 3.5, 4.5])):
        for ls in slices:
            for rs in slices:
                a = array.array(fmt, items)
                b = array.array(fmt, items)
                mv = memoryview(b)
                al = a[ls]
                ar = a[rs]
                if len(al) != len(ar):
                    assert_raises(ValueError, mv.__setitem__, ls, mv[rs])
                else:
                    a[ls] = ar
                    mv[ls] = mv[rs]
                    assert mv == a
                    assert mv.tolist() == a.tolist()
                    assert mv.tobytes() == a.tobytes()
                mv.release()


def test_comparisons():
    a = array.array("L", [1, 2, 3])
    b = array.array("L", [1, 2, 7])
    v = memoryview(a)
    w = memoryview(b)
    for attr in ("__lt__", "__le__", "__gt__", "__ge__"):
        assert getattr(v, attr)(w) is NotImplemented
    assert v != [1, 2, 3]

    # Released view equality.
    v.release()
    assert v == v
    assert v != a
    assert a != v
    assert v != w
    assert w != v
    w.release()

    # NaN inequality, signed zero, cross-type float/int, and unknown formats.
    an = array.array("d", [1.0, float("nan")])
    mn = memoryview(an)
    assert mn != an
    assert mn != mn
    mn.release()
    assert memoryview(array.array("d", [-0.0])) == memoryview(array.array("d", [0.0]))
    assert memoryview(array.array("d", [0.0])) == memoryview(array.array("i", [0]))
    assert memoryview(b"A") != memoryview(b"A").cast("c")
    assert memoryview(b"\x80") != memoryview(b"\x80").cast("b")
    assert memoryview(b"\x7f") == memoryview(b"\x7f").cast("b")
    au = array.array("u", "xyz")
    assert memoryview(au) != au
    assert memoryview(array.array("u", "")) != memoryview(b"")
    class BEPoint(ctypes.BigEndianStructure):
        _fields_ = [("x", ctypes.c_long), ("y", ctypes.c_long)]
    pt = BEPoint(100, 200)
    mp1 = memoryview(pt)
    mp2 = memoryview(pt)
    assert mp1 != mp2
    assert mp1 != pt
    assert_raises(NotImplementedError, mp1.tolist)
    mp1.release()
    mp2.release()

    # Reentrant __buffer__ releasing left view during equality check.
    left = memoryview(bytearray(b"abcd")).cast("h")

    class ReleasingExporter:
        def __buffer__(self, flags):
            left.release()
            return memoryview(b"abcd").cast("h")

    assert (left == ReleasingExporter()) is False
    assert (left != ReleasingExporter()) is True

    # 0D cross-format equality.
    m0_a = memoryview(struct.pack("@L", 1729)).cast("@L", shape=())
    m0_b = memoryview(bytearray(struct.pack("L", 1729))).cast("L", shape=())
    m0_c = memoryview(struct.pack("h", 1729)).cast("h", shape=())
    assert m0_a == m0_b
    assert m0_a == m0_c
    assert m0_a.__ne__(m0_b) is False
    m0_b[()] = 1728
    assert m0_a != m0_b
    assert m0_a.__eq__(m0_b) is False
    m0_a.release()
    m0_b.release()
    m0_c.release()

    # 1D cross-format contiguous & stepped equality.
    ah = array.array("h", [-529, 576, -625, 676, -729])
    ai = array.array("i", [-529, 576, -625, 676, -729])
    vh = memoryview(ah)
    vi = memoryview(ai)
    assert vh == vi
    assert vh[::2] == vi[::2]
    assert vh[::-2] == vi[::-2]
    assert vh != vi[::-1]
    vh.release()
    vi.release()

    # Zero-shape equality across formats.
    e1 = memoryview(b"").cast("h")
    e2 = memoryview(b"").cast("i")
    assert e1 == e2
    e1.release()
    e2.release()

    # ND cross-format & different-shape equality.
    nd_h = memoryview(array.array("h", range(-15, 15))).cast("B").cast("h", shape=(3, 2, 5))
    nd_i = memoryview(array.array("i", range(-15, 15))).cast("B").cast("i", shape=(3, 2, 5))
    nd_diff_shape = memoryview(array.array("i", range(-15, 15))).cast("B").cast("i", shape=(2, 3, 5))
    assert nd_h == nd_i
    assert nd_h != nd_diff_shape
    nd_h.release()
    nd_i.release()
    nd_diff_shape.release()


def test_tobytes_serializing_hash_and_release():
    # tobytes orders C / F / A and BytesIO serialization.
    a = array.array("i", range(12))
    m = memoryview(a).cast("B").cast("i", shape=(2, 3, 2))
    buf = io.BytesIO(m)
    out = bytearray(m.nbytes)
    buf.readinto(out)
    assert m.tobytes() == out
    assert m.tobytes("C") == out
    assert m.tobytes("A") == out
    assert len(m.tobytes("F")) == m.nbytes
    assert m.tobytes("F") != m.tobytes("C")
    assert_raises(ValueError, m.tobytes, "Z")
    m.release()

    # Hashing.
    b = bytes(range(16))
    mv = memoryview(b)
    assert hash(b) == hash(mv)
    assert hash(mv.cast("c", shape=(4, 4))) == hash(b)
    assert hash(mv[::-2]) == hash(b[::-2])
    assert mv.cast("B") == mv.cast("b")
    assert hash(mv.cast("B")) == hash(mv.cast("b"))
    for fmt in ("h", "L", "@h"):
        assert_raises(ValueError, hash, mv.cast(fmt))
    assert_raises(ValueError, hash, memoryview(bytearray(b)))
    mv.release()

    # Repr and released checks.
    mr = memoryview(array.array("d", [1.1, 2.2, 3.3]))
    assert repr(mr).startswith("<memory")
    mr.release()
    assert repr(mr).startswith("<released")
    assert_raises(ValueError, memoryview, mr)
    assert_raises(ValueError, mr.cast, "c")
    assert_raises(ValueError, list, mr)
    assert_raises(ValueError, mr.tolist)
    assert_raises(ValueError, mr.tobytes)
    assert_raises(ValueError, lambda: 1.0 in mr)
    assert_raises(ValueError, mr.__getitem__, 0)
    assert_raises(ValueError, mr.__setitem__, 0, 1)
    for attr in ("obj", "nbytes", "readonly", "itemsize", "format", "ndim",
                 "shape", "strides", "suboffsets", "c_contiguous",
                 "f_contiguous", "contiguous"):
        assert_raises(ValueError, getattr, mr, attr)

    # Nested context manager sharing the same buffer.
    def nested(buf_obj):
        with memoryview(buf_obj):
            pass

    x = bytearray(b"123")
    with memoryview(x) as m1:
        nested(m1)
        assert m1[0] == ord(b"1")


def test_buffer_flags_overflow():
    # gh-126594 (CPython 3.12.8+): overflow on __buffer__(flags) outside C int.
    if sys.version_info < (3, 12, 8):
        return
    int_min = -(2**31)
    int_max = 2**31 - 1
    obj = b"abc"
    for flags in (int_min - 1, int_max + 1):
        assert_raises(OverflowError, obj.__buffer__, flags)


if __name__ == "__main__":
    for fn in (
        test_construction_and_attributes,
        test_cast_zero_shape_and_empty,
        test_cast_invalid,
        test_cast_roundtrip_and_nd,
        test_indexing_and_sequence,
        test_pack_single_formats_and_errors,
        test_slice_and_array_assignment,
        test_comparisons,
        test_tobytes_serializing_hash_and_release,
        test_buffer_flags_overflow,
    ):
        fn()
    print("OK")
