"""zlib: the module surface over the _zlibcore stream.

The same split lib/_io.py and lib/_socket.py use.  _zlibcore owns the
z_stream, the growing output buffer and the handle table -- the parts that
have to be written in assembly over libz -- and everything a program touches
is here: the Compress and Decompress objects, the constants, `zlib.error`,
the keyword arguments and every default.  So each core call takes a fixed
number of positional arguments and answers with a bytes, an int or a tuple.

The core reports a failure as ValueError, because it has no way to raise a
class defined in Python.  Entry points map stream runtime errors to
`zlib.error` while keeping argument-validation failures as `ValueError`.
"""

from _iocore import _opaque_type
from _operator import attrgetter as _attrgetter

import sys as _sys
import _zlibcore

__all__ = [
    "adler32", "compress", "compressobj", "crc32", "decompress",
    "decompressobj", "error", "DEFLATED", "DEF_BUF_SIZE", "DEF_MEM_LEVEL",
    "MAX_WBITS", "ZLIB_VERSION", "ZLIB_RUNTIME_VERSION",
    "Z_BEST_COMPRESSION", "Z_BEST_SPEED", "Z_BLOCK", "Z_DEFAULT_COMPRESSION",
    "Z_DEFAULT_STRATEGY", "Z_FILTERED", "Z_FINISH", "Z_FIXED", "Z_FULL_FLUSH",
    "Z_HUFFMAN_ONLY", "Z_NO_COMPRESSION", "Z_NO_FLUSH", "Z_PARTIAL_FLUSH",
    "Z_RLE", "Z_SYNC_FLUSH", "Z_TREES",
]


class error(Exception):
    """Raised for a corrupt stream, or for a stream used after its end."""


MAX_WBITS = 15
DEFLATED = 8
DEF_MEM_LEVEL = 8
DEF_BUF_SIZE = 16384

Z_NO_COMPRESSION = 0
Z_BEST_SPEED = 1
Z_BEST_COMPRESSION = 9
Z_DEFAULT_COMPRESSION = -1

Z_FILTERED = 1
Z_HUFFMAN_ONLY = 2
Z_RLE = 3
Z_FIXED = 4
Z_DEFAULT_STRATEGY = 0

Z_NO_FLUSH = 0
Z_PARTIAL_FLUSH = 1
Z_SYNC_FLUSH = 2
Z_FULL_FLUSH = 3
Z_FINISH = 4
Z_BLOCK = 5
Z_TREES = 6

__version__ = "1.0"
ZLIB_VERSION = _zlibcore.ZLIB_VERSION
ZLIB_RUNTIME_VERSION = _zlibcore.ZLIB_VERSION

_DEFLATE = 0
_INFLATE = 1


def _as_bytes(data):
    if isinstance(data, (bytes, bytearray)):
        return data
    try:
        mv = memoryview(data)
    except TypeError:
        raise TypeError(
            "a bytes-like object is required, not '%s'"
            % (type(data).__name__,)
        ) from None
    try:
        return mv.tobytes()
    finally:
        mv.release()


def _as_index(val):
    if isinstance(val, int):
        return val
    idx = getattr(type(val), "__index__", None)
    if idx is None:
        raise TypeError(
            "'%s' object cannot be interpreted as an integer"
            % (type(val).__name__,)
        )
    res = idx(val)
    if not isinstance(res, int):
        raise TypeError(
            "__index__ returned non-int (type %s)" % (type(res).__name__,)
        )
    return res


def _as_ssize_t(val):
    res = _as_index(val)
    if res < -(_sys.maxsize + 1) or res > _sys.maxsize:
        raise OverflowError("Python int too large to convert to C ssize_t")
    return res


def crc32(data, value=0):
    """The CRC-32 of data, continuing from value."""
    try:
        return _zlibcore.crc32(_as_bytes(data), _as_index(value) & 0xffffffff)
    except ValueError as e:
        raise error(str(e)) from None


def adler32(data, value=1):
    """The Adler-32 checksum of data, continuing from value."""
    try:
        return _zlibcore.adler32(_as_bytes(data), _as_index(value) & 0xffffffff)
    except ValueError as e:
        raise error(str(e)) from None


def _read_only(slot, doc=None):
    """A field that a program can read and only this module sets."""
    return property(_attrgetter(slot), doc=doc)


class _Stream:
    """What Compress and Decompress share: one core handle, closed once."""

    __slots__ = ("_handle",)

    def __init__(self, mode, level, wbits, memLevel, strategy):
        self._handle = -1
        # Invalid initialization options raise ValueError (matching CPython).
        try:
            self._handle = _zlibcore.stream_new(
                mode, level, wbits, memLevel, strategy)
        except ValueError:
            raise ValueError("Invalid initialization option") from None

    def _set_dict(self, zdict):
        try:
            _zlibcore.stream_set_dict(self._handle, _as_bytes(zdict))
        except ValueError as e:
            self._close()
            raise error(str(e)) from None
        except BaseException:
            self._close()
            raise

    def _feed(self, data, flush, max_length=0):
        if self._handle < 0:
            raise error("stream is already finished")
        try:
            return _zlibcore.stream_feed(self._handle, _as_bytes(data), flush, max_length)
        except ValueError as e:
            raise error(str(e)) from None

    def _close(self):
        h = self._handle
        self._handle = -1
        if h >= 0:
            _zlibcore.stream_free(h)

    def __del__(self):
        try:
            self._close()
        except Exception:
            pass


@_opaque_type
class Compress(_Stream):
    __slots__ = ("_flushed",)

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create 'zlib.Compress' instances")

    def _init(self, level=Z_DEFAULT_COMPRESSION, method=DEFLATED,
              wbits=MAX_WBITS, memLevel=DEF_MEM_LEVEL,
              strategy=Z_DEFAULT_STRATEGY, zdict=None):
        level, method, wbits, memLevel, strategy = map(
            _as_index, (level, method, wbits, memLevel, strategy))
        if zdict is not None:
            zdict = _as_bytes(zdict)
        if method != DEFLATED:
            raise ValueError("Invalid initialization option")
        _Stream.__init__(self, _DEFLATE, level, wbits, memLevel, strategy)
        self._flushed = False
        if zdict is not None:
            self._set_dict(zdict)

    def compress(self, data, /):
        if self._flushed:
            raise error("compressor has already been flushed")
        return self._feed(data, Z_NO_FLUSH)

    def flush(self, mode=Z_FINISH):
        if self._flushed:
            raise error("compressor has already been flushed")
        out = self._feed(b"", mode)
        if mode == Z_FINISH:
            self._flushed = True
            self._close()
        return out

    def copy(self):
        if self._flushed or self._handle < 0:
            raise ValueError("Inconsistent stream state")
        new_handle = _zlibcore.stream_copy(self._handle)
        clone = object.__new__(Compress)
        clone._handle = new_handle
        clone._flushed = False
        return clone

    def __copy__(self):
        return self.copy()

    def __deepcopy__(self, memo):
        return self.copy()


@_opaque_type
class Decompress(_Stream):
    __slots__ = ("_unused", "_tail", "_eof")

    unused_data = _read_only("_unused")
    unconsumed_tail = _read_only("_tail")
    eof = _read_only("_eof")

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create 'zlib.Decompress' instances")

    def _init(self, wbits=MAX_WBITS, zdict=b""):
        wbits = _as_index(wbits)
        try:
            zdict = _as_bytes(zdict)
        except TypeError:
            raise TypeError("zdict argument must support the buffer "
                            "protocol") from None
        _Stream.__init__(self, _INFLATE, 0, wbits, DEF_MEM_LEVEL,
                         Z_DEFAULT_STRATEGY)
        self._unused = b""
        self._tail = b""
        self._eof = False
        if zdict:
            self._set_dict(zdict)

    def _refresh(self):
        eof, tail, unused = _zlibcore.stream_state(self._handle)
        self._eof = eof
        self._tail = tail
        if unused:
            self._unused += unused

    def decompress(self, data, /, max_length=0):
        max_length = _as_ssize_t(max_length)
        if max_length < 0:
            raise ValueError("max_length must be non-negative")
        if self._handle >= 0:
            _zlibcore.stream_drop_tail(self._handle)
        out = self._feed(data, Z_NO_FLUSH, max_length)
        self._refresh()
        return out

    def flush(self, length=DEF_BUF_SIZE, /):
        length = _as_ssize_t(length)
        if length <= 0:
            raise ValueError("length must be greater than zero")
        if self._handle < 0:
            return b""
        out = self._feed(b"", Z_FINISH)
        self._refresh()
        self._close()
        return out

    def copy(self):
        if self._handle < 0:
            raise ValueError("Inconsistent stream state")
        new_handle = _zlibcore.stream_copy(self._handle)
        clone = object.__new__(Decompress)
        clone._handle = new_handle
        clone._unused = self._unused
        clone._tail = self._tail
        clone._eof = self._eof
        return clone

    def __copy__(self):
        return self.copy()

    def __deepcopy__(self, memo):
        return self.copy()


@_opaque_type
class _ZlibDecompressor(_Stream):
    """Create a decompressor object for decompressing data incrementally.

  wbits = 15
  zdict
     The predefined compression dictionary. This is a sequence of bytes
     (such as a bytes object) containing subsequences that are expected
     to occur frequently in the data that is to be compressed. Those
     subsequences that are expected to be most common should come at the
     end of the dictionary. This must be the same dictionary as used by the
     compressor that produced the input data."""

    __slots__ = ("_eof", "_needs_input", "_unused", "_pending")

    eof = _read_only(
        "_eof", "True if the end-of-stream marker has been reached.")
    needs_input = _read_only(
        "_needs_input", "True if more input is needed before more "
        "decompressed data can be produced.")
    unused_data = _read_only(
        "_unused", "Data found after the end of the compressed stream.")

    def __init__(self, wbits=MAX_WBITS, zdict=b""):
        super().__init__(_INFLATE, 0, wbits, DEF_MEM_LEVEL,
                         Z_DEFAULT_STRATEGY)
        self._eof = False
        self._needs_input = True
        self._unused = b""
        self._pending = b""
        if zdict:
            self._set_dict(zdict)

    def decompress(self, data, max_length=-1):
        max_length = _as_ssize_t(max_length)
        if self._eof:
            raise EOFError("End of stream already reached")
        if max_length == 0:
            if data:
                self._pending += bytes(data)
                self._needs_input = False
            return b""
        if self._pending:
            data = self._pending + bytes(data)
            self._pending = b""
        limit = 0 if max_length < 0 else max_length
        out = self._feed(data, Z_NO_FLUSH, limit)
        eof, tail, unused = _zlibcore.stream_state(self._handle)
        self._eof = eof
        if unused:
            self._unused += unused
        self._needs_input = not (eof or tail or self._pending)
        return out


def compressobj(level=Z_DEFAULT_COMPRESSION, method=DEFLATED,
                wbits=MAX_WBITS, memLevel=DEF_MEM_LEVEL,
                strategy=Z_DEFAULT_STRATEGY, zdict=None):
    """A streaming compressor."""
    obj = object.__new__(Compress)
    obj._init(level, method, wbits, memLevel, strategy, zdict)
    return obj


def decompressobj(wbits=MAX_WBITS, zdict=b""):
    """A streaming decompressor.  wbits is read as it is for compressobj()."""
    obj = object.__new__(Decompress)
    obj._init(wbits, zdict)
    return obj


def compress(data, /, level=Z_DEFAULT_COMPRESSION, wbits=MAX_WBITS):
    """Compress data in one call."""
    data = _as_bytes(data)
    try:
        c = compressobj(level, DEFLATED, wbits, DEF_MEM_LEVEL, Z_DEFAULT_STRATEGY)
    except ValueError:
        raise error("Bad compression level") from None
    return c.compress(data) + c.flush()


def decompress(data, /, wbits=MAX_WBITS, bufsize=DEF_BUF_SIZE):
    """Decompress data in one call."""
    data = _as_bytes(data)
    wbits = _as_index(wbits)
    bufsize = _as_ssize_t(bufsize)
    if bufsize < 0:
        raise ValueError("bufsize must be non-negative")
    try:
        d = decompressobj(wbits)
    except ValueError:
        raise error("Error -2 while preparing to decompress data: "
                    "inconsistent stream state") from None
    out = d.decompress(data)
    out += d.flush()
    if not d.eof:
        raise error("Error -5 while decompressing data: incomplete or "
                    "truncated stream")
    return out

import _impcore
_impcore._as_builtins(globals())
del _impcore
