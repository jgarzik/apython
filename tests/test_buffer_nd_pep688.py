# Differential tests for PyBufferProcs, PEP 688, N-D memoryview, and native PickleBuffer.

import array
import gc
import inspect
import io
import pickle
import weakref


def test_nd_memoryview():
    b = bytearray(range(24))
    mv = memoryview(b)

    # 2-D and 3-D cast
    m2 = mv.cast("B", (4, 6))
    print("2d:", m2.ndim, m2.shape, m2.strides, m2.nbytes, m2.c_contiguous, m2.f_contiguous)
    print("2d_list:", m2.tolist())
    print("2d_idx:", m2[0, 0], m2[1, 2], m2[-1, -1])
    m2[1, 2] = 99
    print("2d_mut:", b[8], m2[1, 2])
    print("2d_C:", m2.tobytes("C")[:10])
    print("2d_F:", m2.tobytes("F")[:10])

    m3 = mv.cast("H", (2, 2, 3))
    print("3d:", m3.ndim, m3.shape, m3.strides, m3.itemsize, m3.nbytes)
    print("3d_list:", m3.tolist())
    print("3d_idx:", m3[1, 0, 2])
    m3[1, 0, 2] = 0x1234
    print("3d_mut:", m3[1, 0, 2])

    # 0-D cast
    b4 = bytearray(b"\x01\x00\x00\x00")
    m0 = memoryview(b4).cast("I", ())
    print("0d:", m0.ndim, m0.shape, m0.strides, m0.tolist(), m0[()])
    m0[()] = 42
    print("0d_mut:", m0[()], m0.tolist())

    # N-D equality
    a2 = memoryview(bytes(range(6))).cast("B", (2, 3))
    b2 = memoryview(bytearray(range(6))).cast("B", (2, 3))
    c2 = memoryview(bytes(range(6))).cast("B", (3, 2))
    print("eq:", a2 == b2, a2 == c2, a2 == bytes(range(6)))

    # Slice key classification: all-slice -> NotImplementedError, mixed -> TypeError
    for key in ((slice(None), slice(None)), (0, slice(None)), (slice(None), 0)):
        try:
            _ = a2[key]
        except Exception as e:
            print("key_err:", type(e).__name__)

    # Custom __index__ for writes
    class MyIdx:
        def __index__(self):
            return 77
    m1 = memoryview(bytearray(2))
    m1[0] = MyIdx()
    print("idx_write:", m1[0])

    # gh-92888: releasing view during slice __index__
    m_rel = memoryview(bytearray(b"abcd"))
    class Releaser:
        def __index__(self):
            m_rel.release()
            return 2
    try:
        _ = m_rel[:Releaser()]
    except ValueError as e:
        print("gh92888:", type(e).__name__)

    m3.release()
    m2.release()
    mv.release()
    m0.release()
    m1.release()
    a2.release()
    b2.release()
    c2.release()


def test_pep688_and_flags():
    events = []

    class CustomBuf:
        def __init__(self, data):
            self.data = bytearray(data)

        def __buffer__(self, flags):
            events.append(("get", flags))
            if flags & inspect.BufferFlags.WRITABLE:
                return memoryview(self.data)
            return memoryview(self.data).toreadonly()

        def __release_buffer__(self, view):
            events.append(("rel", view.nbytes))
            view.release()

    cb = CustomBuf(b"hello")
    m = memoryview(cb)
    print("pep688_ro:", bytes(m), m.readonly)
    m.release()

    m2 = memoryview._from_flags(cb, inspect.BufferFlags.WRITABLE)
    print("pep688_rw:", m2.readonly)
    m2[0] = ord("H")
    m2.release()
    print("pep688_data:", bytes(cb.data), "events:", len(events))

    # PyBUF_SIMPLE itemsize check in array.frombytes
    a = array.array("i", [1, 2])
    a2 = array.array("B")
    a2.frombytes(b"xy")
    print("frombytes_ok:", list(a2))
    try:
        a2.frombytes(a)
    except TypeError:
        print("frombytes_arr: TypeError")


class OOB:
    def __init__(self, data):
        self.data = data

    def __reduce_ex__(self, protocol):
        if protocol >= 5:
            return (OOB, (pickle.PickleBuffer(self.data),))
        return (OOB, (bytes(self.data),))


def test_picklebuffer():
    # Basic readonly + writable + raw + release
    pb_ro = pickle.PickleBuffer(b"abcdef")
    m_ro = memoryview(pb_ro)
    print("pb_ro:", bytes(m_ro), m_ro.readonly)
    r_ro = pb_ro.raw()
    print("pb_raw_ro:", r_ro.format, r_ro.shape, r_ro.readonly, bytes(r_ro))
    r_ro.release()
    m_ro.release()
    pb_ro.release()
    pb_ro.release()  # idempotent
    try:
        pb_ro.raw()
    except ValueError:
        print("pb_released_raw: ValueError")

    ba = bytearray(b"hello")
    pb_rw = pickle.PickleBuffer(ba)
    m_rw = memoryview(pb_rw)
    m_rw[0] = ord("J")
    m_rw.release()
    pb_rw.release()
    print("pb_rw_mut:", bytes(ba))

    # Protocol 5 out-of-band pickling
    bufs = []
    dumped = pickle.dumps(OOB(bytearray(b"out-of-band")), protocol=5, buffer_callback=bufs.append)
    print("oob_nbufs:", len(bufs), bytes(bufs[0].raw()))
    restored = pickle.loads(dumped, buffers=bufs)
    print("oob_restored:", bytes(restored.data))

    # Weakref + GC cycle collection
    class SelfBuf:
        def __init__(self):
            self.buf = bytearray(b"cycle")
            self.pb = None

        def __buffer__(self, flags):
            return memoryview(self.buf)

    obj = SelfBuf()
    pb = pickle.PickleBuffer(obj)
    obj.pb = pb
    wpb = weakref.ref(pb)
    wobj = weakref.ref(obj)
    del obj, pb
    gc.collect()
    print("pb_cycle_collected:", wpb() is None, wobj() is None)


test_nd_memoryview()
test_pep688_and_flags()
test_picklebuffer()
