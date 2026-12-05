# Differential regression tests for code-review findings #1-#10.

import array
import io
import signal
import subprocess
import sys
import threading


# --- #1: __buffer__(0) and _from_flags(..., 0) on N-D memoryview ---
def test_1_nd_buffer_no_nd_flag():
    nd = memoryview(bytes(12)).cast("B", (3, 4))
    v1 = nd.__buffer__(0)
    print("1_dunder:", v1.ndim, v1.shape, v1.strides, bytes(v1))
    v1.release()

    v2 = memoryview._from_flags(nd, 0)
    print("1_from_flags:", v2.ndim, v2.shape, v2.strides, bytes(v2))
    v2.release()

    class P:
        def __buffer__(self, flags):
            return nd

    v3 = memoryview._from_flags(P(), 0)
    print("1_pep688:", v3.ndim, v3.shape, v3.strides, bytes(v3))
    v3.release()
    nd.release()


# --- #2: memoryview slice-assign from array once threaded ---
def test_2_threaded_slice_assign_array():
    t = threading.Thread(target=lambda: None)
    t.start()
    t.join()
    ba = bytearray(4)
    m = memoryview(ba)
    m[:] = array.array("B", [1, 2, 3, 4])
    print("2_assign:", list(ba))
    m.release()


# --- #3: print from signal handler must not self-deadlock TextIOWrapper ---
def test_3_signal_print_no_deadlock():
    code = """
import signal, sys
hits = 0
def handler(signum, frame):
    global hits
    hits += 1
    print("sig", hits, end=" ")
    if hits < 15:
        signal.setitimer(signal.ITIMER_REAL, 0.001)
signal.signal(signal.SIGALRM, handler)
signal.setitimer(signal.ITIMER_REAL, 0.001)
while hits < 15:
    print("m", end="")
signal.setitimer(signal.ITIMER_REAL, 0)
print("DONE", hits >= 15)
"""
    p = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=10)
    print("3_sig:", p.returncode, "DONE True" in p.stdout)


# --- #4: N-D and 0-D iteration, reversed, and containment ---
def test_4_nd_0d_iter_contains():
    m2 = memoryview(bytes(range(12))).cast("B", (3, 4))
    m0 = memoryview(b"a").cast("B", ())
    for label, fn in [
        ("list_m2", lambda: list(m2)),
        ("rev_m2", lambda: list(reversed(m2))),
        ("in_m2", lambda: 0 in m2),
        ("list_m0", lambda: list(m0)),
        ("rev_m0", lambda: list(reversed(m0))),
        ("in_m0", lambda: 97 in m0),
    ]:
        try:
            res = fn()
            print("4_" + label + ":", "OK", res)
        except Exception as e:
            print("4_" + label + ":", type(e).__name__)
    m2.release()
    m0.release()


# --- #5: unsigned 64-bit ('Q', 'L') store >= 2**63 ---
def test_5_unsigned_64bit_store():
    for fmt in ("Q", "L"):
        a = array.array(fmt, [0])
        m = memoryview(a)
        m[0] = (1 << 63) + 42
        print("5_" + fmt + "_hi:", m[0], a[0])
        m[0] = (1 << 64) - 1
        print("5_" + fmt + "_max:", m[0], a[0])
        for bad in (-1, 1 << 64):
            try:
                m[0] = bad
            except ValueError as e:
                print("5_" + fmt + "_bad:", type(e).__name__, fmt in str(e))
        m.release()


# --- #6: PEP 688 exporters in bytes/bytearray operations ---
def test_6_pep688_bytes_ops():
    class A:
        def __init__(self, data=b"ab"):
            self._data = data
        def __buffer__(self, flags):
            return memoryview(self._data)

    print("6_join:", b"-".join([A(b"ab"), b"x", A(b"cd")]))
    print("6_badd:", b"x" + A(b"yz"))
    ba = bytearray(b"x")
    print("6_baadd:", ba + A(b"yz"))
    ba.extend(A(b"12"))
    ba += A(b"34")
    print("6_baext:", bytes(ba))
    ba[1:3] = A(b"PQ")
    print("6_baslice:", bytes(ba))
    print("6_find:", b"xxabyy".find(A(b"ab")), b"abxx".startswith(A(b"ab")), b"xxab".endswith(A(b"ab")))
    print("6_replace:", b"xxabyy".replace(A(b"ab"), A(b"ZZ")))


# --- #7: unraisable report flushes sys.stderr first ---
def test_7_unraisable_flushes_stderr():
    code = """
import sys
sys.stderr.write("before-unraisable ")
class D:
    def __del__(self):
        raise RuntimeError("in del")
D()
"""
    p = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, timeout=10)
    err = p.stderr
    idx_before = err.find("before-unraisable ")
    idx_exc = err.find("Exception ignored")
    print("7_order:", p.returncode, idx_before >= 0, idx_exc > idx_before)


# --- #8: cast() format/ndim/zero-shape rules ---
def test_8_cast_validation():
    cases = [
        ("nonbyte_1d", lambda: memoryview(array.array("i", [1, 2])).cast("I")),
        ("nd_to_nd", lambda: memoryview(bytes(12)).cast("B", (2, 6)).cast("B", (3, 4))),
        ("zero_in_shape", lambda: memoryview(b"abcd").cast("B", (0,))),
        ("empty_with_shape", lambda: memoryview(b"").cast("B", (0, 2))),
        ("empty_1d_noshape", lambda: memoryview(b"").cast("H").shape),
    ]
    for label, fn in cases:
        try:
            r = fn()
            print("8_" + label + ":", "OK", r)
        except Exception as e:
            print("8_" + label + ":", type(e).__name__)


# --- #9: N-D first-dimension slicing, 0-D Ellipsis, exact error types ---
def test_9_nd_slice_and_0d_ellipsis():
    m2 = memoryview(bytes(range(12))).cast("B", (3, 4))
    s1 = m2[0:1]
    print("9_s1:", s1.shape, s1.strides, s1.c_contiguous, s1.tolist())
    s2 = m2[1:3]
    print("9_s2:", s2.shape, s2.strides, s2.c_contiguous, s2.tolist())
    s3 = m2[::-1]
    print("9_s3:", s3.shape, s3.strides, s3.c_contiguous, s3.tolist())
    s4 = m2[::2]
    print("9_s4:", s4.shape, s4.strides, s4.c_contiguous, s4.tolist())
    s1.release(); s2.release(); s3.release(); s4.release()

    for label, fn in [
        ("too_many_dims", lambda: m2[0, 1, 2]),
        ("oob_dim1", lambda: m2[5, 0]),
        ("oob_dim2", lambda: m2[0, 5]),
        ("nd_ellipsis", lambda: m2[...]),
    ]:
        try:
            fn()
        except Exception as e:
            print("9_" + label + ":", type(e).__name__, str(e))
    m2.release()

    m0 = memoryview(b"a").cast("B", ())
    me = m0[...]
    print("9_0d_ellipsis:", type(me).__name__, me.ndim, me.shape, me[()])
    me.release()
    m0.release()


# --- #10: uninitialized close(), non-readable/writable UnsupportedOperation, strided readinto ---
def test_10_io_edges():
    for cls in (io.BufferedReader, io.BufferedWriter, io.BufferedRandom, io.TextIOWrapper):
        obj = cls.__new__(cls)
        try:
            obj.close()
            print("10_uninit_" + cls.__name__ + ":", "None")
        except Exception as e:
            print("10_uninit_" + cls.__name__ + ":", type(e).__name__)

    class NonRead(io.RawIOBase):
        def readable(self):
            return False

    class NonWrite(io.RawIOBase):
        def writable(self):
            return False

    for label, fn in [
        ("nonread", lambda: io.BufferedReader(NonRead())),
        ("nonwrite", lambda: io.BufferedWriter(NonWrite())),
    ]:
        try:
            fn()
        except Exception as e:
            print("10_" + label + ":", type(e).__name__)

    sv = memoryview(bytearray(10))[::2]
    try:
        io.BytesIO(b"12345").readinto(sv)
    except Exception as e:
        print("10_strided_readinto:", type(e).__name__)
    sv.release()


if __name__ == "__main__":
    test_1_nd_buffer_no_nd_flag()
    test_2_threaded_slice_assign_array()
    test_3_signal_print_no_deadlock()
    test_4_nd_0d_iter_contains()
    test_5_unsigned_64bit_store()
    test_6_pep688_bytes_ops()
    test_7_unraisable_flushes_stderr()
    test_8_cast_validation()
    test_9_nd_slice_and_0d_ellipsis()
    test_10_io_edges()
