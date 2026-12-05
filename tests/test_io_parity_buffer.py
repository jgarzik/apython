# Differential tests for BytesIO, StringIO, FileIO, Buffered*, and TextIOWrapper parity.

import array
import errno
import gc
import io
import os
import pickle
import tempfile


def test_bytesio():
    # Keyword argument initial_bytes and unknown kwarg rejection
    b = io.BytesIO(initial_bytes=b"hello")
    print("bio_kw:", b.getvalue())
    try:
        io.BytesIO(b"x", foo=1)
    except TypeError:
        print("bio_bad_kw: TypeError")

    # Zero-length write after overseek must not zero-fill
    b = io.BytesIO(b"12345")
    b.seek(8)
    print("bio_overseek_zero:", b.write(b""), b.getvalue())
    print("bio_overseek_write:", b.write(b"Z"), b.getvalue())

    # Pickling + __getstate__ / __setstate__ + user attributes
    b = io.BytesIO(b"abcdef")
    b.seek(3)
    b.tag = "kept"
    st = b.__getstate__()
    print("bio_state:", len(st), st[0], st[1], st[2])
    b2 = pickle.loads(pickle.dumps(b))
    print("bio_unpickled:", b2.getvalue(), b2.tell(), b2.tag)
    b.close()
    for fn in (b.__getstate__, lambda: b.__setstate__((b"x", 0, None))):
        try:
            fn()
        except ValueError:
            print("bio_closed_state: ValueError")


def test_stringio():
    # Wide Unicode character-indexed tell/seek
    wide = "\U0002030a\U00020347"
    s = io.StringIO(wide)
    print("sio_wide:", s.write(wide), s.tell(), s.getvalue() == wide)
    print("sio_seek_cur_end:", s.seek(0, 1), s.seek(0, 2))

    # Zero-length write after overseek must not zero-fill
    s = io.StringIO("12345")
    s.seek(8)
    print("sio_overseek_zero:", s.write(""), s.getvalue())

    # Pickling preserves user attrs and does not double-translate \r\n
    s = io.StringIO("a\nb\r\nc\rd", newline="\r\n")
    s.custom = 99
    s2 = pickle.loads(pickle.dumps(s))
    print("sio_pickle_crlf:", repr(s2.getvalue()), s2.custom)

    # __setstate__ type vs value errors
    s3 = io.StringIO()
    for bad in (("", "", 0.0, None), ("", "", -1, None)):
        try:
            s3.__setstate__(bad)
        except Exception as e:
            print("sio_setstate_err:", type(e).__name__)


def test_fileio_and_buffered():
    # Opener negative fd message and EBADF
    for neg in (-1, -2):
        try:
            open("nonexistent", "r", opener=lambda p, f, n=neg: n)
        except ValueError as e:
            print("opener_neg:", str(e))

    fd, path = tempfile.mkstemp(prefix="apy_io_parity_")
    os.close(fd)
    try:
        try:
            open(path, "rb", opener=lambda p, f: fd)
        except OSError as e:
            print("opener_ebadf:", e.errno == errno.EBADF)
    finally:
        os.unlink(path)

    # BufferedWriter.write with multi-byte array returns byte count
    raw = io.BytesIO()
    bw = io.BufferedWriter(raw)
    arr = array.array("i", range(10))
    n = bw.write(arr)
    bw.flush()
    print("bw_array_write:", n, len(raw.getvalue()))

    # BufferedReader uninitialized, closed checks, bad readinto, char dev tell
    br = io.BufferedReader(io.BytesIO(b"abcdef"))
    try:
        br.__init__(io.BytesIO(b"abc"), buffer_size=0)
    except ValueError:
        pass
    try:
        br.read()
    except ValueError:
        print("br_uninit: ValueError")

    br = io.BufferedReader(io.BytesIO(b"abcdef"))
    br.close()
    for name, fn in [
        ("peek", br.peek),
        ("read1", lambda: br.read1(1)),
        ("readinto", lambda: br.readinto(bytearray(2))),
        ("readinto1", lambda: br.readinto1(bytearray(2))),
    ]:
        try:
            fn()
        except ValueError:
            print("br_closed:", name)

    # Bad readinto return type/value -> OSError (with TypeError cause on bad type)
    class BadRI(io.BytesIO):
        def __init__(self, rv):
            super().__init__(b"1234")
            self._rv = rv
        def readinto(self, b):
            return self._rv

    for rv in (-1, b""):
        try:
            io.BufferedReader(BadRI(rv)).readline()
        except OSError as e:
            print("bad_ri:", type(e).__name__, type(e.__cause__).__name__)

    # Character pseudo-device tell() clamps at 0
    class CharDev(io.BytesIO):
        def seek(self, *a):
            return 0
        def tell(self):
            return 0
    cd = io.BufferedReader(CharDev(b"12"))
    print("chardev:", cd.read(1), cd.tell())

    # BufferedRandom.truncate rewinds unread buffer
    rand = io.BufferedRandom(io.BytesIO(b"0123456789"))
    rand.read(2)
    print("rand_trunc:", rand.truncate(), rand.raw.getvalue())


def test_textiowrapper():
    # _CHUNK_SIZE write buffering + reentrant flush ordering (gh-119506)
    writes = []
    class TrackIO(io.RawIOBase):
        reentered = False
        def writable(self):
            return True
        def write(self, b):
            if not self.reentered:
                self.reentered = True
                tw.write("middle")
            writes.append(bytes(b))
            return len(b)

    buf = TrackIO()
    tw = io.TextIOWrapper(buf, encoding="ascii")
    cs = tw._CHUNK_SIZE
    tw.write("abc")
    tw.write("def")
    print("tw_buffered_before:", len(writes))
    tw.write("g" * cs)
    tw.flush()
    print("tw_reentrant:", writes[0], writes[1], len(writes[2]) == cs)

    # UTF-8-SIG BOM on append/reconfigure/seek
    raw = io.BytesIO()
    t = io.TextIOWrapper(raw, encoding="utf-8-sig")
    t.write("aaa")
    t.flush()
    t.seek(0, io.SEEK_END)
    t.write("xxx")
    t.flush()
    print("bom_append:", raw.getvalue())
    t.seek(0)
    t.write("bbb")
    t.flush()
    print("bom_seek0:", raw.getvalue())

    raw2 = io.BytesIO()
    t2 = io.TextIOWrapper(raw2, encoding="ascii")
    t2.write("foo\n")
    t2.reconfigure(encoding="utf-8-sig")
    t2.write("\xe9\n")
    t2.flush()
    print("bom_reconf:", raw2.getvalue())

    # Non-text codec rejected
    try:
        io.TextIOWrapper(io.BytesIO(), encoding="base64")
    except LookupError:
        print("non_text_codec: LookupError")

    # Constructor type/surrogate/NUL errors
    for kw in ({"encoding": 42}, {"encoding": "\udcfe"}, {"encoding": "utf-8\0"}):
        try:
            io.TextIOWrapper(io.BytesIO(), **kw)
        except Exception as e:
            print("tw_ctor_err:", type(e).__name__)

    print("text_enc_mod:", io.text_encoding.__module__)


test_bytesio()
test_stringio()
test_fileio_and_buffered()
test_textiowrapper()
