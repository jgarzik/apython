"""_io - the streams module, assembled from its two halves.

CPython implements all of _io in C.  Here the raw layer and the type objects
are assembly, in the builtin module _iocore, and everything stacked on top of
them -- the buffering and the text layer -- is this file.  The split is an
implementation detail and is not visible from outside: the types built in
_iocore already say _io in their __module__, and CPython's own Lib/io.py
imports every name it needs from here and works unchanged.

The classes below are meant to be read against CPython's Lib/_pyio.py, which
is its readable replica of the same C module.  This is not that file, and
must not be named _pyio: CPython ships one, and on a path where its stdlib is
visible theirs would win -- and theirs opens with `from io import ...`, a
circle that only closes if the whole C module is already there.

What is deliberately not here: the threading locks, since there is one
thread; ResourceWarning, since there is no warnings filter to hear it; and
the Windows paths.

The decoders are the one place this departs from CPython in shape rather than
size.  CPython reaches for codecs.lookup() for every encoding; codecs is
CPython's own Python module and is not always on the path here, so utf-8,
ascii and latin-1 -- which is every encoding the interpreter itself uses --
are served directly out of _codecs, and codecs is consulted only for the
rest.
"""


import _codecs
import _iocore
import _thread
import _threadcore
import abc
import sys as _sys

from _iocore import (BlockingIOError, BytesIO, DEFAULT_BUFFER_SIZE, FileIO,
                     UnsupportedOperation, _BufferedIOBase,
                     _IOBase, _RawIOBase, _TextIOBase)

__all__ = ["BlockingIOError", "open", "open_code", "IOBase", "RawIOBase",
           "FileIO", "BytesIO", "StringIO", "BufferedIOBase",
           "BufferedReader", "BufferedWriter", "BufferedRandom",
           "BufferedRWPair", "TextIOBase", "TextIOWrapper",
           "UnsupportedOperation", "IncrementalNewlineDecoder",
           "DEFAULT_BUFFER_SIZE", "text_encoding"]

SEEK_SET = 0
SEEK_CUR = 1
SEEK_END = 2

_BLOCKSIZE = DEFAULT_BUFFER_SIZE


# --- the decoders and encoders -------------------------------------------

class _Utf8IncrementalDecoder:
    """utf-8 without going through codecs, which may not be importable.

    _codecs.utf_8_decode already holds back an incomplete trailing sequence
    and reports what it consumed, so the state is just the bytes it did not
    take.
    """

    def __init__(self, errors="strict"):
        self.errors = errors
        self.buffer = b""

    def decode(self, data, final=False):
        data = self.buffer + bytes(data)
        text, consumed = _codecs.utf_8_decode(data, self.errors, final)
        self.buffer = data[consumed:]
        return text

    def reset(self):
        self.buffer = b""

    def getstate(self):
        return (self.buffer, 0)

    def setstate(self, state):
        self.buffer = state[0]


class _SingleByteIncrementalDecoder:
    """ascii and latin-1: one byte in, one character out, so never split."""

    def __init__(self, decode, errors="strict"):
        self._decode = decode
        self.errors = errors

    def decode(self, data, final=False):
        return self._decode(bytes(data), self.errors)[0]

    def reset(self):
        pass

    def getstate(self):
        return (b"", 0)

    def setstate(self, state):
        pass


def _normalize_encoding(encoding):
    if encoding is None:
        return "utf-8"
    name = encoding.lower().replace("_", "-")
    if name in ("utf-8", "utf8", "u8", "utf"):
        return "utf-8"
    if name in ("ascii", "us-ascii", "646", "ansi-x3.4-1968"):
        return "ascii"
    if name in ("latin-1", "latin1", "iso-8859-1", "iso8859-1", "8859",
                "cp819", "latin", "l1"):
        return "latin-1"
    return name


def _make_decoder(encoding, errors):
    name = _normalize_encoding(encoding)
    if name == "utf-8":
        return _Utf8IncrementalDecoder(errors)
    if name == "ascii":
        return _SingleByteIncrementalDecoder(_codecs.ascii_decode, errors)
    if name == "latin-1":
        return _SingleByteIncrementalDecoder(_codecs.latin_1_decode, errors)
    import codecs
    return codecs.getincrementaldecoder(encoding)(errors)


class _SimpleIncrementalEncoder:
    def __init__(self, encode_fn, errors):
        self._encode = encode_fn
        self._errors = errors

    def encode(self, s, final=False):
        return self._encode(s, self._errors)[0]

    def reset(self):
        pass

    def getstate(self):
        return 0

    def setstate(self, state):
        pass


def _make_encoder(encoding, errors):
    name = _normalize_encoding(encoding)
    if name == "utf-8":
        return _SimpleIncrementalEncoder(_codecs.utf_8_encode, errors)
    if name == "ascii":
        return _SimpleIncrementalEncoder(_codecs.ascii_encode, errors)
    if name == "latin-1":
        return _SimpleIncrementalEncoder(_codecs.latin_1_encode, errors)
    import codecs
    return codecs.getincrementalencoder(encoding)(errors)


def _validate_text_encoding(encoding):
    name = _normalize_encoding(encoding)
    if name in ("utf-8", "ascii", "latin-1"):
        return
    import codecs
    info = codecs.lookup(encoding)
    if not getattr(info, "_is_text_encoding", True):
        raise LookupError(
            "%r is not a text encoding; use codecs.open() to handle arbitrary codecs"
            % (encoding,)
        )


def _validate_errors(errors):
    if not isinstance(errors, str):
        raise TypeError(
            "TextIOWrapper() argument 'errors' must be str or None, not %s"
            % type(errors).__name__
        )
    errors.encode("utf-8")
    if "\x00" in errors:
        raise ValueError("embedded null character")
    import sys as _sys
    if _sys.flags.dev_mode:
        _codecs.lookup_error(errors)


def text_encoding(*args):
    n = len(args)
    if n < 1:
        raise TypeError("text_encoding expected at least 1 argument, got 0")
    if n > 2:
        raise TypeError("text_encoding expected at most 2 arguments, got %d" % n)
    encoding = args[0]
    stacklevel = _ssize(args[1]) if n == 2 else 2
    if encoding is None:
        if _sys.flags.warn_default_encoding:
            import warnings
            warnings.warn(
                "'encoding' argument not specified",
                EncodingWarning,
                stacklevel + 1,
            )
        if _sys.flags.utf8_mode:
            return "utf-8"
        return "locale"
    return encoding


# --- what every stream gets, whatever it is made of ------------------------
#
# CPython puts these on the C _IOBase, so a FileIO or a BytesIO has them
# without anyone writing them twice.  _iocore._IOBase is a heaptype, so they
# can be attached from here -- which keeps the generic code in Python and out
# of the assembly, and is why open(path, "rb", buffering=0) has a readline at
# all: it hands back the raw file itself, with no buffered layer above it.


def _size_or_none(value):
    """A size argument that accepts None, converted as CPython converts it.

    Every size here is a C Py_ssize_t on CPython's side, so the conversion
    happens BEFORE the method does anything -- which matters, because a
    method that validates late has already moved its cursor.  `read(0.0)` on a
    BufferedReader raised TypeError from a slice deep inside, having first
    written a FLOAT into _read_pos; every later read on that object then
    failed too.
    """
    if value is None or isinstance(value, int):
        return value
    try:
        method = type(value).__index__
    except AttributeError:
        raise TypeError("argument should be integer or None, not '%s'"
                        % (type(value).__name__,)) from None
    result = method(value)
    if not isinstance(result, int):
        raise TypeError("__index__ returned non-int (type %s)"
                        % (type(result).__name__,))
    return result


def _ssize(value):
    """A size argument that does NOT accept None; CPython's other wording."""
    if isinstance(value, int):
        return value
    try:
        method = type(value).__index__
    except AttributeError:
        raise TypeError("'%s' object cannot be interpreted as an integer"
                        % (type(value).__name__,)) from None
    result = method(value)
    if not isinstance(result, int):
        raise TypeError("__index__ returned non-int (type %s)"
                        % (type(result).__name__,))
    return result


def _iobase_readline(self, size=-1):
    if size is None:
        size = -1
    peek = getattr(self, "peek", None)
    res = bytearray()
    while size < 0 or len(res) < size:
        n = 1
        if peek is not None:
            readahead = peek(1)
            if not readahead:
                break
            found = readahead.find(b"\n") + 1
            n = found if found > 0 else len(readahead)
            if size >= 0:
                n = min(n, size - len(res))
        chunk = self.read(n)
        if not chunk:
            break
        res += chunk
        if res.endswith(b"\n"):
            break
    return bytes(res)


def _iobase_readlines(self, hint=None):
    if hint is None or hint <= 0:
        return list(self)
    n = 0
    lines = []
    for line in self:
        lines.append(line)
        n += len(line)
        if n >= hint:
            break
    return lines


def _iobase_writelines(self, lines):
    if self.closed:
        raise ValueError("I/O operation on closed file.")
    for line in lines:
        self.write(line)


def _iobase_iter(self):
    if self.closed:
        raise ValueError("I/O operation on closed file.")
    return self


def _iobase_next(self):
    line = self.readline()
    if not line:
        raise StopIteration
    return line


def _iobase_fileno(self):
    raise UnsupportedOperation("fileno")


def _iobase_isatty(self):
    if self.closed:
        raise ValueError("I/O operation on closed file.")
    return False


def _iobase_flush(self):
    if self.closed:
        raise ValueError("I/O operation on closed file.")


for _name, _fn in (("readline", _iobase_readline),
                   ("readlines", _iobase_readlines),
                   ("writelines", _iobase_writelines),
                   ("__iter__", _iobase_iter),
                   ("__next__", _iobase_next),
                   ("fileno", _iobase_fileno),
                   ("isatty", _iobase_isatty),
                   ("flush", _iobase_flush)):
    if not hasattr(_iocore._IOBase, _name):
        setattr(_iocore._IOBase, _name, _fn)
del _name, _fn


# --- the abstract layer ---------------------------------------------------

class IOBase(_iocore._IOBase, metaclass=abc.ABCMeta):
    """The methods every stream has, whatever it is made of.

    Everything here is defined in terms of the four a concrete class must
    supply -- readinto, write, seek and close -- so a new stream type needs
    only those.
    """

    def _unsupported(self, name):
        # CPython's C module raises the bare operation name here, and code
        # that matches on the message sees that one, not a prettier one.
        raise UnsupportedOperation(name)

    def seek(self, pos, whence=0):
        self._unsupported("seek")

    def tell(self):
        return self.seek(0, 1)

    def truncate(self, pos=None):
        self._unsupported("truncate")

    def flush(self):
        if self.__closed:
            raise ValueError("I/O operation on closed file.")

    __closed = False

    def close(self):
        if not self.__closed:
            try:
                self.flush()
            finally:
                self.__closed = True

    def seekable(self):
        return False

    def _checkSeekable(self, msg=None):
        if not self.seekable():
            raise UnsupportedOperation(
                "not seekable" if msg is None else msg)
        return True

    def readable(self):
        return False

    def _checkReadable(self, msg=None):
        if not self.readable():
            raise UnsupportedOperation(
                "not readable" if msg is None else msg)
        return True

    def writable(self):
        return False

    def _checkWritable(self, msg=None):
        if not self.writable():
            raise UnsupportedOperation(
                "not writable" if msg is None else msg)
        return True

    @property
    def closed(self):
        return self.__closed

    def _checkClosed(self, msg=None):
        if self.closed:
            raise ValueError("I/O operation on closed file."
                             if msg is None else msg)

    def __enter__(self):
        self._checkClosed()
        return self

    def __exit__(self, *args):
        self.close()

    def fileno(self):
        self._unsupported("fileno")

    def isatty(self):
        self._checkClosed()
        return False

    def readline(self, size=-1):
        # peek() is the fast path: without it a line costs one read() per
        # character, which is what a stream with no peek falls back to.
        size = _size_or_none(size)
        if size is None:
            size = -1
        peek = getattr(self, "peek", None)
        res = bytearray()
        while size < 0 or len(res) < size:
            b = 1
            if peek is not None:
                readahead = peek(1)
                if not readahead:
                    break
                n = readahead.find(b"\n") + 1
                if n > 0:
                    b = n
                else:
                    b = len(readahead)
                if size >= 0:
                    b = min(b, size - len(res))
            chunk = self.read(b)
            if not chunk:
                break
            res += chunk
            if res.endswith(b"\n"):
                break
        return bytes(res)

    def __iter__(self):
        self._checkClosed()
        return self

    def __next__(self):
        line = self.readline()
        if not line:
            raise StopIteration
        return line

    def readlines(self, hint=None):
        hint = _size_or_none(hint)
        if hint is None or hint <= 0:
            return list(self)
        n = 0
        lines = []
        for line in self:
            lines.append(line)
            n += len(line)
            if n >= hint:
                break
        return lines

    def writelines(self, lines):
        self._checkClosed()
        for line in lines:
            self.write(line)


def _push_down(pyclass, coretype):
    """Copy a Python base's methods onto the _iocore type it derives from.

    CPython's C `_io._IOBase` carries this whole surface, and its own
    Lib/io.py builds on it DIRECTLY rather than on the Python class here:
    `class IOBase(_io._IOBase, metaclass=abc.ABCMeta)` is what everything
    written against `io.IOBase` really derives from.  A method that lives
    only on this module's IOBase is invisible to all of it -- gzip.GzipFile
    derives from io.BufferedIOBase and so had no `closed` and no
    `__enter__`, and `with gzip.open(...)` was a TypeError about the context
    manager protocol.

    So the definitions are written once, here, and pushed down onto the core
    type, which is what makes the split invisible from either direction.
    Anything the assembly already defines is left alone.
    """
    skip = ("__dict__", "__weakref__", "__module__", "__qualname__",
            "__doc__", "__abstractmethods__", "_abc_impl", "__slots__")
    for name, value in list(vars(pyclass).items()):
        if name in skip:
            continue
        if name in vars(coretype):
            continue
        setattr(coretype, name, value)


_push_down(IOBase, _iocore._IOBase)


class RawIOBase(_iocore._RawIOBase, IOBase):

    def read(self, size=-1):
        if size is None or size < 0:
            return self.readall()
        b = bytearray(size)
        n = self.readinto(b)
        if n is None:
            return None
        del b[n:]
        return bytes(b)

    def readall(self):
        res = bytearray()
        while True:
            data = self.read(_BLOCKSIZE)
            if not data:
                break
            res += data
        if res:
            return bytes(res)
        return data

    def readinto(self, b):
        self._unsupported("readinto")

    def write(self, b):
        self._unsupported("write")


_push_down(RawIOBase, _iocore._RawIOBase)


class BufferedIOBase(_iocore._BufferedIOBase, IOBase):

    def read(self, size=-1):
        self._unsupported("read")

    def read1(self, size=-1):
        self._unsupported("read1")

    def readinto(self, b):
        return self._readinto(b, read1=False)

    def readinto1(self, b):
        return self._readinto(b, read1=True)

    def _readinto(self, b, read1):
        if not isinstance(b, memoryview):
            b = memoryview(b)
        b = b.cast("B")
        if read1:
            data = self.read1(len(b))
        else:
            data = self.read(len(b))
        n = len(data)
        b[:n] = data
        return n

    def write(self, b):
        self._unsupported("write")

    def detach(self):
        self._unsupported("detach")


class _BufferedIOMixin(BufferedIOBase):
    """The part of a buffered stream that is just forwarding to the raw one."""

    _ok = False
    _raw = None

    def __init__(self, raw):
        self._raw = raw

    def _check_init(self):
        if not self._ok:
            raise ValueError("I/O operation on uninitialized object")

    def __getstate__(self):
        raise TypeError("cannot pickle '%s' object" % (type(self).__name__,))

    def seek(self, pos, whence=0):
        new_position = self._checkDetached().seek(pos, whence)
        if new_position < 0:
            raise OSError("seek() returned an invalid position")
        return new_position

    def tell(self):
        pos = self._checkDetached().tell()
        if pos < 0:
            raise OSError("tell() returned an invalid position")
        return pos

    def truncate(self, pos=None):
        self._check_init()
        self._checkClosed()
        self._checkWritable()
        self.flush()
        if pos is None:
            pos = self.tell()
        return self.raw.truncate(pos)

    def flush(self):
        raw = self._checkDetached()
        if self.closed:
            raise ValueError("flush of closed file")
        raw.flush()

    def _dealloc_warn(self, source):
        if self._raw is not None:
            warn = getattr(self._raw, "_dealloc_warn", None)
            if warn is not None:
                try:
                    warn(source)
                except Exception:
                    pass

    def close(self):
        self._check_init()
        if self.raw is not None and not self.closed:
            if getattr(self, "_finalizing", False):
                self._dealloc_warn(self)
            try:
                self.flush()
            finally:
                self.raw.close()

    def detach(self):
        self._check_init()
        if self.raw is None:
            raise ValueError("raw stream has been detached")
        self.flush()
        raw = self._raw
        self._raw = None
        return raw

    def _checkDetached(self):
        self._check_init()
        if self._raw is None:
            raise ValueError("raw stream has been detached")
        return self._raw

    @property
    def closed(self):
        return self._checkDetached().closed

    @property
    def raw(self):
        return self._raw

    @property
    def name(self):
        return self._checkDetached().name

    @property
    def mode(self):
        return self._checkDetached().mode

    def __repr__(self):
        modname = self.__class__.__module__
        clsname = self.__class__.__qualname__
        try:
            name = self.name
        except Exception:
            return "<%s.%s>" % (modname, clsname)
        return "<%s.%s name=%r>" % (modname, clsname, name)

    def fileno(self):
        return self._checkDetached().fileno()

    def isatty(self):
        return self._checkDetached().isatty()

    def readable(self):
        return self._checkDetached().readable()

    def writable(self):
        return self._checkDetached().writable()

    def seekable(self):
        return self._checkDetached().seekable()

    def _lock_label(self):
        try:
            return repr(self)
        except Exception:
            return "<%s.%s>" % (self.__class__.__module__,
                                self.__class__.__qualname__)

    def flush_and_close(self):
        self.close()


def _BufferedLock(label):
    """Non-reentrant per-stream lock implemented in native _threadcore so
    acquire+owner tracking and owner clear+release have no Python signal
    re-entry window. Does NOT reference the owning stream."""
    return _threadcore.owned_lock_new(label)


class BufferedReader(_BufferedIOMixin):
    """Reads ahead in blocks so a per-line loop is not a syscall per line."""
    __text_signature__ = "(raw, buffer_size=DEFAULT_BUFFER_SIZE)"

    def __init__(self, raw, buffer_size=DEFAULT_BUFFER_SIZE):
        self._ok = False
        if not raw.readable():
            raise UnsupportedOperation("File or stream is not readable.")
        _BufferedIOMixin.__init__(self, raw)
        buffer_size = _ssize(buffer_size)
        if buffer_size <= 0:
            raise ValueError("invalid buffer size")
        if buffer_size > 0x7FFFFFFF:
            raise MemoryError("out of memory")
        self.buffer_size = buffer_size
        self._reset_read_buf()
        self._ok = True
        self._read_lock = _BufferedLock(self._lock_label())

    def _reset_read_buf(self):
        self._read_buf = b""
        self._read_pos = 0

    def _raw_readinto(self, mv):
        n = self.raw.readinto(mv)
        if n is None:
            return None
        if not isinstance(n, int):
            try:
                raise TypeError(
                    "raw readinto() returned non-integer (type %s)"
                    % type(n).__name__
                )
            except TypeError as exc:
                raise OSError("raw readinto() returned invalid type") from exc
        if n < 0 or n > len(mv):
            raise OSError(
                "raw readinto() returned invalid length %d "
                "(should have been between 0 and %d)" % (n, len(mv))
            )
        return n

    def _raw_read(self, n):
        readinto = getattr(self.raw, "readinto", None)
        if readinto is not None:
            buf = bytearray(n)
            got = self._raw_readinto(memoryview(buf))
            if got is None:
                return None
            if got == 0:
                return b""
            return bytes(buf[:got])
        chunk = self.raw.read(n)
        if chunk is None:
            return None
        if not isinstance(chunk, (bytes, bytearray)):
            raise OSError("raw read() returned invalid type")
        if len(chunk) > n:
            raise OSError("raw read() returned too much data")
        return bytes(chunk)

    def readable(self):
        # Not a bare True: after detach() there is no raw stream to be
        # readable, and CPython raises rather than answering.
        self._checkDetached()
        return True

    def writable(self):
        # A reader is never writable, and CPython answers that without
        # consulting the raw stream -- so it still answers after detach(),
        # where readable() and seekable() raise.
        return False

    def read(self, size=None):
        self._check_init()
        size = _size_or_none(size)
        if size is not None and size < -1:
            raise ValueError("invalid number of bytes to read")
        with self._read_lock:
            return self._read_unlocked(size)

    def _read_unlocked(self, n=None):
        self._checkDetached()
        self._checkClosed("read of closed file")
        nodata_val = b""
        empty_values = (b"", None)
        buf = self._read_buf
        pos = self._read_pos

        # A read of everything: drain the buffer, then the raw stream.
        if n is None or n == -1:
            self._reset_read_buf()
            chunks = [buf[pos:]]
            while True:
                chunk = self.raw.read()
                if chunk in empty_values:
                    nodata_val = chunk
                    break
                chunks.append(chunk)
            return b"".join(chunks) or nodata_val

        avail = len(buf) - pos
        if n <= avail:
            self._read_pos += n
            return buf[pos:pos + n]

        chunks = [buf[pos:]]
        wanted = max(self.buffer_size, n)
        while avail < n:
            chunk = self._raw_read(wanted)
            if chunk in empty_values:
                nodata_val = chunk
                break
            avail += len(chunk)
            chunks.append(chunk)
        # The last chunk usually overshoots; what is past n becomes the
        # buffer, which is the whole point of reading ahead.
        n = min(n, avail)
        out = b"".join(chunks)
        self._read_buf = out[n:]
        self._read_pos = 0
        return out[:n] if out else nodata_val

    def peek(self, size=0):
        self._check_init()
        self._checkClosed("peek of closed file")
        with self._read_lock:
            return self._peek_unlocked(_ssize(size))

    def _peek_unlocked(self, n=0):
        self._checkDetached()
        self._checkClosed("peek of closed file")
        want = min(n, self.buffer_size)
        have = len(self._read_buf) - self._read_pos
        if have < want or have <= 0:
            to_read = self.buffer_size - have
            current = self._raw_read(to_read)
            if current:
                self._read_buf = self._read_buf[self._read_pos:] + current
                self._read_pos = 0
        return self._read_buf[self._read_pos:]

    def read1(self, size=-1):
        self._checkDetached()
        self._checkClosed("read of closed file")
        size = _ssize(size)
        if size < 0:
            size = self.buffer_size
        if size == 0:
            return b""
        with self._read_lock:
            self._peek_unlocked(1)
            return self._read_unlocked(min(size, len(self._read_buf)
                                           - self._read_pos))

    def _readinto(self, buf, read1):
        self._checkDetached()
        self._checkClosed("readinto of closed file")
        if not isinstance(buf, memoryview):
            buf = memoryview(buf)
        buf = buf.cast("B")
        with self._read_lock:
            written = 0
            n = len(self._read_buf) - self._read_pos
            if n > 0:
                if n >= len(buf):
                    buf[:len(buf)] = self._read_buf[self._read_pos:self._read_pos + len(buf)]
                    self._read_pos += len(buf)
                    return len(buf)
                buf[:n] = self._read_buf[self._read_pos:self._read_pos + n]
                self._read_pos += n
                written = n
            self._reset_read_buf()
            while written < len(buf):
                remaining = len(buf) - written
                if remaining > self.buffer_size:
                    n = self._raw_readinto(buf[written:])
                    if n is None:
                        if written > 0:
                            break
                        return None
                    if n == 0:
                        break
                    written += n
                    if read1:
                        break
                elif not (read1 and written):
                    data = self._raw_read(self.buffer_size)
                    if data is None:
                        if written > 0:
                            break
                        return None
                    if not data:
                        break
                    take = min(len(data), remaining)
                    buf[written:written + take] = data[:take]
                    written += take
                    if take < len(data):
                        self._read_buf = data[take:]
                        self._read_pos = 0
                    if read1:
                        break
                else:
                    break
            return written

    def tell(self):
        self._check_init()
        with self._read_lock:
            pos = _BufferedIOMixin.tell(self) - len(self._read_buf) + self._read_pos
            if pos < 0:
                pos = 0
            return pos

    def seek(self, pos, whence=0):
        self._check_init()
        if whence not in (0, 1, 2):
            raise ValueError("invalid whence value")
        self._checkClosed("seek of closed file")
        with self._read_lock:
            if whence == 1:
                pos -= len(self._read_buf) - self._read_pos
            pos = _BufferedIOMixin.seek(self, pos, whence)
            self._reset_read_buf()
            return pos


class BufferedWriter(_BufferedIOMixin):
    """Collects writes until there is a block's worth, then makes one."""
    __text_signature__ = "(raw, buffer_size=DEFAULT_BUFFER_SIZE)"

    def __init__(self, raw, buffer_size=DEFAULT_BUFFER_SIZE):
        self._ok = False
        if not raw.writable():
            raise UnsupportedOperation("File or stream is not writable.")
        _BufferedIOMixin.__init__(self, raw)
        buffer_size = _ssize(buffer_size)
        if buffer_size <= 0:
            raise ValueError("invalid buffer size")
        if buffer_size > 0x7FFFFFFF:
            raise MemoryError("out of memory")
        self.buffer_size = buffer_size
        self._write_buf = bytearray()
        self._ok = True
        self._write_lock = _BufferedLock(self._lock_label())

    def readable(self):
        return False

    def writable(self):
        self._checkDetached()
        return True

    def write(self, b):
        self._checkDetached()
        if isinstance(b, str):
            raise TypeError("can't write str to binary stream")
        if self.closed:
            raise ValueError("write to closed file")
        with memoryview(b) as view:
            with self._write_lock:
                if self.closed:
                    raise ValueError("write to closed file")
                before = len(self._write_buf)
                self._write_buf.extend(view.cast("B"))
                written = len(self._write_buf) - before
                if len(self._write_buf) > self.buffer_size:
                    try:
                        self._flush_unlocked()
                    except BlockingIOError as e:
                        if len(self._write_buf) > self.buffer_size:
                            over = len(self._write_buf) - self.buffer_size
                            written -= over
                            del self._write_buf[-over:]
                            raise BlockingIOError(e.errno, e.strerror, written)
                return written

    def truncate(self, pos=None):
        self._check_init()
        self._checkClosed()
        self._checkWritable()
        with self._write_lock:
            self._flush_unlocked()
            if pos is None:
                pos = self.raw.tell()
            return self.raw.truncate(pos)

    def flush(self):
        self._check_init()
        if self.closed:
            raise ValueError("flush of closed file")
        with self._write_lock:
            if self.closed:
                raise ValueError("flush of closed file")
            self._flush_unlocked()

    def _flush_unlocked(self):
        while self._write_buf:
            n = self.raw.write(self._write_buf)
            if n is None:
                raise BlockingIOError(
                    11, "write could not complete without blocking", 0)
            if n > len(self._write_buf) or n < 0:
                raise OSError("write() returned incorrect number of bytes")
            del self._write_buf[:n]

    def tell(self):
        self._check_init()
        return _BufferedIOMixin.tell(self) + len(self._write_buf)

    def seek(self, pos, whence=0):
        self._check_init()
        if whence not in (0, 1, 2):
            raise ValueError("invalid whence value")
        self._checkClosed("seek of closed file")
        with self._write_lock:
            self._flush_unlocked()
            return _BufferedIOMixin.seek(self, pos, whence)

    def close(self):
        self._check_init()
        with self._write_lock:
            if self.raw is None or self.closed:
                return
            if getattr(self, "_finalizing", False):
                self._dealloc_warn(self)
        # Drop _write_lock across self.flush() so subclass overrides and
        # BufferedWriter.flush() can acquire it, then re-acquire for raw.close().
        try:
            self.flush()
        finally:
            with self._write_lock:
                if self.raw is not None:
                    self.raw.close()


class BufferedRandom(BufferedWriter, BufferedReader):
    """Both at once, for a file opened with a +.

    The rule that makes it work is that a read has to flush what is pending
    and a write has to discard what was read ahead; otherwise the two
    buffers disagree about where the file position is.
    """
    __text_signature__ = "(raw, buffer_size=DEFAULT_BUFFER_SIZE)"

    def __init__(self, raw, buffer_size=DEFAULT_BUFFER_SIZE):
        self._ok = False
        if not raw.seekable():
            raise UnsupportedOperation("not seekable")
        BufferedReader.__init__(self, raw, buffer_size)
        BufferedWriter.__init__(self, raw, buffer_size)

    def seek(self, pos, whence=0):
        self._check_init()
        if whence not in (0, 1, 2):
            raise ValueError("invalid whence value")
        self.flush()
        if self._read_buf:
            # The raw stream is ahead of where the caller thinks it is.
            self.raw.seek(self._read_pos - len(self._read_buf), 1)
        pos = self.raw.seek(pos, whence)
        self._reset_read_buf()
        if pos < 0:
            raise OSError("seek() returned invalid position")
        return pos

    def tell(self):
        self._check_init()
        if self._write_buf:
            return BufferedWriter.tell(self)
        return BufferedReader.tell(self)

    def truncate(self, pos=None):
        self._check_init()
        self._checkClosed()
        self._checkWritable()
        with self._write_lock:
            if self._read_buf:
                self.raw.seek(self._read_pos - len(self._read_buf), 1)
                self._reset_read_buf()
            self._flush_unlocked()
            if pos is None:
                pos = self.raw.tell()
            return self.raw.truncate(pos)

    def read(self, size=None):
        self._check_init()
        size = _size_or_none(size)
        if size is None:
            size = -1
        self.flush()
        return BufferedReader.read(self, size)

    def readinto(self, b):
        self._check_init()
        self.flush()
        return BufferedReader.readinto(self, b)

    def peek(self, size=0):
        self._check_init()
        size = _ssize(size)
        self.flush()
        return BufferedReader.peek(self, size)

    def read1(self, size=-1):
        self._check_init()
        size = _ssize(size)
        self.flush()
        return BufferedReader.read1(self, size)

    def readinto1(self, b):
        self._check_init()
        self.flush()
        return BufferedReader.readinto1(self, b)

    def write(self, b):
        self._check_init()
        if self._read_buf:
            self.raw.seek(self._read_pos - len(self._read_buf), 1)
            self._reset_read_buf()
        return BufferedWriter.write(self, b)

    def readable(self):
        self._checkDetached()
        return True

    def writable(self):
        self._checkDetached()
        return True


class BufferedRWPair(BufferedIOBase):
    """Two unrelated raw streams read from and written to as one object.

    Lib/io.py imports it by name, so it has to exist; a socket is the only
    thing that really wants it, and there are no sockets here.  It is
    deliberately NOT a BufferedRandom: the two halves have separate positions
    and it is not seekable.
    """

    def __init__(self, reader, writer, buffer_size=DEFAULT_BUFFER_SIZE):
        if not reader.readable():
            raise UnsupportedOperation("File or stream is not readable.")
        if not writer.writable():
            raise UnsupportedOperation("File or stream is not writable.")
        self.reader = BufferedReader(reader, buffer_size)
        self.writer = BufferedWriter(writer, buffer_size)

    def read(self, size=-1):
        size = _size_or_none(size)
        if size is None:
            size = -1
        return self.reader.read(size)

    def readinto(self, b):
        return self.reader.readinto(b)

    def write(self, b):
        return self.writer.write(b)

    def peek(self, size=0):
        return self.reader.peek(_ssize(size))

    def read1(self, size=-1):
        return self.reader.read1(_ssize(size))

    def readinto1(self, b):
        return self.reader.readinto1(b)

    def readable(self):
        return self.reader.readable()

    def writable(self):
        return self.writer.writable()

    def flush(self):
        return self.writer.flush()

    def _dealloc_warn(self, source):
        for stream in (self.reader, self.writer):
            if stream is not None:
                warn = getattr(stream, "_dealloc_warn", None)
                if warn is not None:
                    try:
                        warn(source)
                    except Exception:
                        pass

    def close(self):
        if getattr(self, "_finalizing", False):
            self._dealloc_warn(self)
        try:
            self.writer.close()
        finally:
            self.reader.close()

    def isatty(self):
        return self.reader.isatty() or self.writer.isatty()

    @property
    def closed(self):
        return self.writer.closed


# --- the text layer -------------------------------------------------------

_push_down(BufferedIOBase, _iocore._BufferedIOBase)


class TextIOBase(_iocore._TextIOBase, IOBase):

    def read(self, size=-1):
        self._unsupported("read")

    def write(self, s):
        self._unsupported("write")

    def truncate(self, pos=None):
        self._unsupported("truncate")

    def readline(self):
        self._unsupported("readline")

    def detach(self):
        self._unsupported("detach")

    @property
    def encoding(self):
        return None

    @property
    def newlines(self):
        return None

    @property
    def errors(self):
        return None


_push_down(TextIOBase, _iocore._TextIOBase)


class IncrementalNewlineDecoder:
    """Universal newlines, on top of a byte decoder.

    Translating "\\r\\n" is the whole difficulty: the pair can arrive split
    across two reads, so a trailing "\\r" has to be held back until the next
    chunk says whether an "\\n" follows it.
    """

    def __init__(self, decoder, translate, errors="strict"):
        self.decoder = decoder
        self.errors = errors
        self.translate = translate
        self.seennl = 0
        self.pendingcr = False

    def decode(self, input, final=False):
        if self.decoder is None:
            output = input
        else:
            output = self.decoder.decode(input, final=final)
        if self.pendingcr and (output or final):
            output = "\r" + output
            self.pendingcr = False

        if output.endswith("\r") and not final:
            output = output[:-1]
            self.pendingcr = True

        if output:
            if "\r\n" in output:
                self.seennl |= 4        # \r\n
                rest = output.replace("\r\n", "")
            else:
                rest = output
            if "\n" in rest:
                self.seennl |= 1        # \n
            if "\r" in rest:
                self.seennl |= 2        # \r

        if self.translate and "\r" in output:
            output = output.replace("\r\n", "\n").replace("\r", "\n")
        return output

    def getstate(self):
        if self.decoder is None:
            buf = b""
            flag = 0
        else:
            state = self.decoder.getstate()
            buf = state[0]
            flag = state[1] << 1
        return (buf, flag | int(self.pendingcr))

    def setstate(self, state):
        buf, flag = state
        self.pendingcr = bool(flag & 1)
        if self.decoder is not None:
            self.decoder.setstate((buf, flag >> 1))

    def reset(self):
        self.seennl = 0
        self.pendingcr = False
        if self.decoder is not None:
            self.decoder.reset()

    @property
    def newlines(self):
        return (None,
                "\n",
                "\r",
                ("\r", "\n"),
                "\r\n",
                ("\n", "\r\n"),
                ("\r", "\r\n"),
                ("\r", "\n", "\r\n"))[self.seennl]


class TextIOWrapper(TextIOBase):
    """str on one side, a buffered byte stream on the other."""

    _CHUNK_SIZE = 8192
    _ok = False
    _buffer = None

    def _check_init(self):
        if not self._ok:
            raise ValueError("I/O operation on uninitialized object")

    def __getstate__(self):
        raise TypeError("cannot pickle '%s' object" % (type(self).__name__,))

    def __init__(self, buffer, encoding=None, errors=None, newline=None,
                 line_buffering=False, write_through=False):
        self._ok = False
        if newline is not None and not isinstance(newline, str):
            raise TypeError("illegal newline type: %r" % (type(newline),))
        if newline not in (None, "", "\n", "\r", "\r\n"):
            raise ValueError("illegal newline value: %r" % (newline,))
        if encoding is None:
            import sys as _sys
            if _sys.flags.warn_default_encoding:
                import warnings
                warnings.warn(
                    "'encoding' argument not specified",
                    EncodingWarning,
                    2,
                )
            if _sys.flags.utf8_mode:
                encoding = "utf-8"
            else:
                import _locale
                encoding = _locale.getencoding() or "utf-8"
        elif not isinstance(encoding, str):
            raise TypeError(
                "TextIOWrapper() argument 'encoding' must be str or None, not %s"
                % type(encoding).__name__
            )
        else:
            encoding.encode("utf-8")
            if "\x00" in encoding:
                raise ValueError("embedded null character")
            if encoding == "locale":
                import _locale
                encoding = _locale.getencoding() or "utf-8"
        if errors is None:
            errors = "strict"
        else:
            _validate_errors(errors)

        _validate_text_encoding(encoding)

        self._buffer = buffer
        self._decoded_chars = ""
        self._decoded_chars_used = 0
        self._pending_bytes = []
        self._pending_bytes_count = 0
        self._snapshot = None
        self._seekable = self._telling = self.buffer.seekable()
        self._has_read1 = hasattr(self.buffer, "read1")
        self._configure(encoding, errors, newline, line_buffering,
                        write_through)
        self._ok = True

    def _configure(self, encoding, errors, newline, line_buffering,
                   write_through):
        self._encoding = encoding
        self._errors = errors
        self._encoder = None
        self._decoder = None
        self._readnl = newline
        self._readtranslate = newline is None
        self._readuniversal = not newline
        self._writetranslate = newline != ""
        self._writenl = newline or "\n"
        self._line_buffering = bool(line_buffering)
        self._write_through = bool(write_through)
        norm = _normalize_encoding(encoding)
        if norm in ("utf-8", "ascii", "latin-1") and errors in (
            "strict", "ignore", "replace", "surrogateescape", "surrogatepass"
        ):
            self._fast_enc = norm
        else:
            self._fast_enc = None

        if self._seekable and self._buffer.writable():
            position = self._buffer.tell()
            if position != 0:
                try:
                    self._get_encoder().setstate(0)
                except LookupError:
                    pass

    def _writeflush(self):
        while True:
            pending = []
            while True:
                try:
                    pending.append(self._pending_bytes.pop())
                except IndexError:
                    break
            if not pending:
                break
            self._pending_bytes_count = 0
            if len(pending) == 1:
                data = pending[0]
            else:
                pending.reverse()
                data = b"".join(pending)
            self.buffer.write(data)

    def __repr__(self):
        parts = ["<%s.%s" % (self.__class__.__module__,
                             self.__class__.__qualname__)]
        try:
            name = self.name
        except Exception:
            pass
        else:
            parts.append(" name=%r" % (name,))
        try:
            mode = self.mode
        except Exception:
            pass
        else:
            parts.append(" mode=%r" % (mode,))
        parts.append(" encoding=%r>" % (self.encoding,))
        return "".join(parts)

    @property
    def encoding(self):
        return self._encoding

    @property
    def errors(self):
        return self._errors

    @property
    def line_buffering(self):
        return self._line_buffering

    @property
    def write_through(self):
        return self._write_through

    @property
    def buffer(self):
        return self._buffer

    def seekable(self):
        self._check_init()
        if self.closed:
            raise ValueError("I/O operation on closed file.")
        return self._seekable

    def readable(self):
        return self._checkDetached().readable()

    def writable(self):
        return self._checkDetached().writable()

    def flush(self):
        self._check_init()
        if self.closed:
            raise ValueError("I/O operation on closed file.")
        self._writeflush()
        self.buffer.flush()
        self._telling = self._seekable

    def _dealloc_warn(self, source):
        if self._buffer is not None:
            warn = getattr(self._buffer, "_dealloc_warn", None)
            if warn is not None:
                try:
                    warn(source)
                except Exception:
                    pass

    def close(self):
        self._check_init()
        if self.buffer is not None and not self.closed:
            if getattr(self, "_finalizing", False):
                self._dealloc_warn(self)
            try:
                self.flush()
            finally:
                self.buffer.close()

    def _checkDetached(self):
        self._check_init()
        if self._buffer is None:
            raise ValueError("underlying buffer has been detached")
        return self._buffer

    @property
    def closed(self):
        return self._checkDetached().closed

    @property
    def name(self):
        return self._checkDetached().name

    def fileno(self):
        return self._checkDetached().fileno()

    def isatty(self):
        return self._checkDetached().isatty()

    def _get_encoder(self):
        if self._encoder is None:
            self._encoder = _make_encoder(self._encoding, self._errors)
        return self._encoder

    def _get_decoder(self):
        if self._decoder is None:
            decoder = _make_decoder(self._encoding, self._errors)
            if self._readuniversal:
                decoder = IncrementalNewlineDecoder(decoder,
                                                    self._readtranslate)
            self._decoder = decoder
        return self._decoder

    def write(self, s):
        if (type(self) is TextIOWrapper and self._ok
                and type(s) is str
                and self._fast_enc is not None
                and (self._encoder is None
                     or type(self._encoder) is _SimpleIncrementalEncoder)
                and self._snapshot is None
                and self._decoder is None):
            buf = self._buffer
            if type(buf) is BufferedWriter and buf._ok:
                raw = buf._raw
                if type(raw) is FileIO and not raw.closed:
                    length = len(s)
                    haslf = ((self._writetranslate or self._line_buffering)
                             and "\n" in s)
                    if haslf and self._writetranslate and self._writenl != "\n":
                        s = s.replace("\n", self._writenl)
                    b = s.encode(self._fast_enc, self._errors)
                    flush_buf = self._line_buffering and (haslf or "\r" in s)
                    needflush = self._write_through or flush_buf
                    if b:
                        if len(b) >= self._CHUNK_SIZE:
                            chunks = []
                            while self._pending_bytes:
                                chunks.append(self._pending_bytes.pop())
                            self._pending_bytes_count = 0
                            if chunks:
                                chunks.reverse()
                                chunks.append(b)
                                data = b"".join(chunks)
                            else:
                                data = b
                        else:
                            self._pending_bytes.append(b)
                            self._pending_bytes_count += len(b)
                            if (self._pending_bytes_count >= self._CHUNK_SIZE
                                    or needflush):
                                chunks = []
                                while self._pending_bytes:
                                    chunks.append(self._pending_bytes.pop())
                                self._pending_bytes_count = 0
                                if len(chunks) == 1:
                                    data = chunks[0]
                                else:
                                    chunks.reverse()
                                    data = b"".join(chunks)
                            else:
                                return length
                    elif flush_buf:
                        chunks = []
                        while self._pending_bytes:
                            chunks.append(self._pending_bytes.pop())
                        self._pending_bytes_count = 0
                        if len(chunks) == 1:
                            data = chunks[0]
                        elif chunks:
                            chunks.reverse()
                            data = b"".join(chunks)
                        else:
                            data = b""
                    else:
                        return length
                    with buf._write_lock:
                        if raw.closed:
                            raise ValueError("write to closed file")
                        wbuf = buf._write_buf
                        if data:
                            wbuf.extend(data)
                        if flush_buf or len(wbuf) > buf.buffer_size:
                            while wbuf:
                                n = raw.write(wbuf)
                                if n is None:
                                    if not flush_buf and len(wbuf) > buf.buffer_size:
                                        over = len(wbuf) - buf.buffer_size
                                        del wbuf[-over:]
                                        raise BlockingIOError(
                                            11,
                                            "write could not complete without blocking",
                                            len(data) - over,
                                        )
                                    raise BlockingIOError(
                                        11,
                                        "write could not complete without blocking",
                                        0,
                                    )
                                if n > len(wbuf) or n < 0:
                                    raise OSError(
                                        "write() returned incorrect number of bytes"
                                    )
                                del wbuf[:n]
                    return length
        self._check_init()
        if self.closed:
            raise ValueError("I/O operation on closed file.")
        if not isinstance(s, str):
            raise TypeError("can't write %s to text stream"
                            % s.__class__.__name__)
        self._checkWritable()
        length = len(s)
        haslf = (self._writetranslate or self._line_buffering) and "\n" in s
        if haslf and self._writetranslate and self._writenl != "\n":
            s = s.replace("\n", self._writenl)
        b = self._get_encoder().encode(s)
        if not isinstance(b, bytes):
            raise TypeError(
                "encoder should return a bytes object, not %r"
                % type(b).__name__
            )
        flush_buf = self._line_buffering and (haslf or "\r" in s)
        needflush = self._write_through or flush_buf
        if b:
            if len(b) >= self._CHUNK_SIZE:
                self._writeflush()
                self.buffer.write(b)
                if flush_buf:
                    self.buffer.flush()
            else:
                self._pending_bytes.append(b)
                self._pending_bytes_count += len(b)
                if self._pending_bytes_count >= self._CHUNK_SIZE or needflush:
                    self._writeflush()
                    if flush_buf:
                        self.buffer.flush()
        elif flush_buf:
            self._writeflush()
            self.buffer.flush()
        if self._snapshot is not None:
            self._set_decoded_chars("")
            self._snapshot = None
        if self._decoder:
            self._decoder.reset()
        return length

    def _set_decoded_chars(self, chars):
        self._decoded_chars = chars
        self._decoded_chars_used = 0

    def _get_decoded_chars(self, n=None):
        offset = self._decoded_chars_used
        if n is None:
            chars = self._decoded_chars[offset:]
        else:
            chars = self._decoded_chars[offset:offset + n]
        self._decoded_chars_used += len(chars)
        return chars

    def _rewind_decoded_chars(self, n):
        if self._decoded_chars_used < n:
            raise AssertionError("rewind decoded_chars out of bounds")
        self._decoded_chars_used -= n

    def _read_chunk(self):
        """One block in, one batch of characters out.

        The snapshot is what makes tell() possible: a decoder state plus the
        bytes that had not been consumed when it was taken is enough to
        replay the decode from a known position.
        """
        if self._decoder is None:
            raise ValueError("no decoder")

        if self._telling:
            dec_buffer, dec_flags = self._decoder.getstate()

        if self._has_read1:
            input_chunk = self.buffer.read1(self._CHUNK_SIZE)
        else:
            input_chunk = self.buffer.read(self._CHUNK_SIZE)
        eof = not input_chunk
        decoded_chars = self._decoder.decode(input_chunk, eof)
        self._set_decoded_chars(decoded_chars)

        if self._telling:
            self._snapshot = (dec_flags, dec_buffer + input_chunk)
        return not eof

    def tell(self):
        self._checkClosed()
        if not self._seekable:
            raise UnsupportedOperation("underlying stream is not seekable")
        if not self._telling:
            raise OSError("telling position disabled by next() call")
        self.flush()
        position = self.buffer.tell()
        decoder = self._decoder
        if decoder is None or self._snapshot is None:
            if self._decoded_chars:
                raise AssertionError("pending decoded text")
            return position

        dec_flags, next_input = self._snapshot
        position -= len(next_input)
        chars_to_skip = self._decoded_chars_used
        if chars_to_skip == 0:
            return position

        # Replay the decode from the snapshot, one byte at a time, until as
        # many characters have come out as the caller has consumed.  That
        # byte offset is the answer; a character position would not be, since
        # the caller may hand it back as a seek.
        saved_state = decoder.getstate()
        try:
            decoder.setstate((b"", dec_flags))
            start_pos = position
            start_flags = dec_flags
            bytes_fed = 0
            chars_decoded = 0
            need_eof = 0
            for i in range(len(next_input)):
                bytes_fed += 1
                chars_decoded += len(decoder.decode(next_input[i:i + 1]))
                dec_buffer, dec_flags = decoder.getstate()
                if not dec_buffer and chars_decoded <= chars_to_skip:
                    start_pos += bytes_fed
                    start_flags = dec_flags
                    chars_to_skip -= chars_decoded
                    bytes_fed = 0
                    chars_decoded = 0
                if chars_decoded >= chars_to_skip:
                    break
            else:
                # The snapshot ran out before enough characters came back, so
                # replaying this cookie needs the decoder told about EOF.
                # need_eof was never set and never passed, so _unpack_cookie
                # read it as False and seek(tell()) mis-decoded a pending
                # '\r' at the end of the buffer.
                chars_decoded += len(decoder.decode(b"", final=True))
                need_eof = 1
                if chars_decoded < chars_to_skip:
                    raise OSError("can't reconstruct logical file position")
            return self._pack_cookie(start_pos, start_flags,
                                     bytes_fed, chars_to_skip, need_eof)
        finally:
            decoder.setstate(saved_state)

    def _pack_cookie(self, position, dec_flags=0, bytes_to_feed=0,
                     chars_to_skip=0, need_eof=False):
        return (position | (dec_flags << 64) | (bytes_to_feed << 128)
                | (chars_to_skip << 192) | bool(need_eof) << 256)

    def _unpack_cookie(self, bigint):
        rest, position = divmod(bigint, 1 << 64)
        rest, dec_flags = divmod(rest, 1 << 64)
        rest, bytes_to_feed = divmod(rest, 1 << 64)
        need_eof, chars_to_skip = divmod(rest, 1 << 64)
        return position, dec_flags, bytes_to_feed, chars_to_skip, bool(need_eof)

    def seek(self, cookie, whence=0):
        def _reset_encoder(position):
            has_state = position != 0
            if self._encoder is not None:
                if has_state:
                    self._encoder.setstate(0)
                else:
                    self._encoder.reset()
            elif has_state and self.writable():
                try:
                    self._get_encoder().setstate(0)
                except LookupError:
                    pass

        self._check_init()
        if self.closed:
            raise ValueError("tell on closed file")
        if not self._seekable:
            raise UnsupportedOperation("underlying stream is not seekable")
        if whence == SEEK_CUR:
            if cookie != 0:
                raise UnsupportedOperation(
                    "can't do nonzero cur-relative seeks")
            cookie = self.tell()
        elif whence == SEEK_END:
            if cookie != 0:
                raise UnsupportedOperation(
                    "can't do nonzero end-relative seeks")
            self.flush()
            position = self.buffer.seek(0, whence)
            self._set_decoded_chars("")
            self._snapshot = None
            if self._decoder:
                self._decoder.reset()
            _reset_encoder(position)
            return position
        if whence != 0:
            raise ValueError("unsupported whence (%r)" % (whence,))
        if cookie < 0:
            raise ValueError("negative seek position %r" % (cookie,))
        self.flush()

        start_pos, dec_flags, bytes_to_feed, chars_to_skip, need_eof = \
            self._unpack_cookie(cookie)
        self.buffer.seek(start_pos)
        self._set_decoded_chars("")
        self._snapshot = None

        if cookie == 0 and self._decoder:
            self._decoder.reset()
        elif self._decoder or dec_flags or chars_to_skip:
            self._decoder = self._decoder or self._get_decoder()
            self._decoder.setstate((b"", dec_flags))
            self._snapshot = (dec_flags, b"")

        if chars_to_skip:
            input_chunk = self.buffer.read(bytes_to_feed)
            self._set_decoded_chars(
                self._decoder.decode(input_chunk, need_eof))
            self._snapshot = (dec_flags, input_chunk)
            if len(self._decoded_chars) < chars_to_skip:
                raise OSError("can't restore logical file position")
            self._decoded_chars_used = chars_to_skip

        _reset_encoder(cookie)
        return cookie

    def read(self, size=None):
        self._check_init()
        self._checkClosed()
        self._checkReadable()
        self._writeflush()
        size = _size_or_none(size)
        if size is None:
            size = -1
        decoder = self._decoder or self._get_decoder()
        if size < 0:
            result = (self._get_decoded_chars()
                      + decoder.decode(self.buffer.read(), final=True))
            self._set_decoded_chars("")
            self._snapshot = None
            return result
        eof = False
        result = self._get_decoded_chars(size)
        while len(result) < size and not eof:
            eof = not self._read_chunk()
            result += self._get_decoded_chars(size - len(result))
        return result

    def __next__(self):
        self._telling = False
        line = self.readline()
        if not line:
            self._snapshot = None
            self._telling = self._seekable
            raise StopIteration
        return line

    def readline(self, size=None):
        self._check_init()
        if self.closed:
            raise ValueError("read from closed file")
        self._writeflush()
        if size is not None:
            size = _ssize(size)
        if size is None:
            size = -1
        line = self._get_decoded_chars()
        start = 0
        if not self._decoder:
            self._get_decoder()
        pos = endpos = None
        while True:
            if self._readtranslate:
                # The decoder has already turned every ending into "\n".
                pos = line.find("\n", start)
                if pos >= 0:
                    endpos = pos + 1
                    break
                start = len(line)
            elif self._readuniversal:
                # Untranslated: a lone "\r" at the end of what is decoded so
                # far might be half of a "\r\n", so wait for more.
                nlpos = line.find("\n", start)
                crpos = line.find("\r", start)
                if crpos == -1:
                    if nlpos == -1:
                        start = len(line)
                    else:
                        endpos = nlpos + 1
                        break
                elif nlpos == -1:
                    if crpos == len(line) - 1:
                        start = len(line)
                    else:
                        endpos = crpos + 1
                        break
                elif nlpos < crpos:
                    endpos = nlpos + 1
                    break
                elif nlpos == crpos + 1:
                    endpos = crpos + 2
                    break
                else:
                    endpos = crpos + 1
                    break
            else:
                pos = line.find(self._readnl, start)
                if pos >= 0:
                    endpos = pos + len(self._readnl)
                    break
                start = max(0, len(line) - len(self._readnl) + 1)

            if size >= 0 and len(line) >= size:
                endpos = size
                break

            while self._read_chunk():
                if self._decoded_chars:
                    break
            if self._decoded_chars:
                line += self._get_decoded_chars()
            else:
                self._set_decoded_chars("")
                self._snapshot = None
                return line

        if size >= 0 and endpos > size:
            endpos = size

        self._rewind_decoded_chars(len(line) - endpos)
        return line[:endpos]

    @property
    def newlines(self):
        return self._decoder.newlines if self._decoder else None

    def detach(self):
        if self.buffer is None:
            raise ValueError("buffer is already detached")
        self.flush()
        buffer = self._buffer
        self._buffer = None
        return buffer

    def truncate(self, pos=None):
        self.flush()
        return self.buffer.truncate(pos)

    def reconfigure(self, *, encoding=None, errors=None, newline=Ellipsis,
                    line_buffering=None, write_through=None):
        self._check_init()
        if self._decoder is not None and (encoding is not None
                                          or errors is not None
                                          or newline is not Ellipsis):
            raise UnsupportedOperation(
                "It is not possible to set the encoding or newline of "
                "stream after the first read")
        if encoding is not None:
            if not isinstance(encoding, str):
                raise TypeError(
                    "reconfigure() argument 'encoding' must be str or None, not %s"
                    % type(encoding).__name__
                )
            encoding.encode("utf-8")
            if encoding == "locale":
                import _locale
                encoding = _locale.getencoding() or "utf-8"
            else:
                if "\x00" in encoding:
                    encoding = encoding.split("\x00", 1)[0]
                _validate_text_encoding(encoding)
        if errors is not None:
            _validate_errors(errors)
        if newline is not Ellipsis:
            if newline is not None and not isinstance(newline, str):
                raise TypeError("illegal newline type: %r" % (type(newline),))
            if newline not in (None, "", "\n", "\r", "\r\n"):
                raise ValueError("illegal newline value: %r" % (newline,))
        if line_buffering is not None:
            lb = _ssize(line_buffering)
            if lb < -0x80000000 or lb > 0x7FFFFFFF:
                raise OverflowError("Python int too large to convert to C int")
            line_buffering = bool(lb)
        else:
            line_buffering = self.line_buffering
        if write_through is not None:
            wt = _ssize(write_through)
            if wt < -0x80000000 or wt > 0x7FFFFFFF:
                raise OverflowError("Python int too large to convert to C int")
            write_through = bool(wt)
        else:
            write_through = self.write_through
        if errors is None:
            errors = self._errors if encoding is None else "strict"
        if encoding is None:
            encoding = self._encoding
        if newline is Ellipsis:
            newline = self._readnl
        self.flush()
        self._configure(encoding, errors, newline, line_buffering,
                        write_through)


class StringIO(TextIOBase):
    """Text I/O implementation using an in-memory character buffer."""

    __slots__ = (
        "_sio_chunks",
        "_sio_buf",
        "_sio_len",
        "_sio_pos",
        "_sio_closed",
        "_sio_ok",
        "_sio_readnl",
        "_sio_writenl",
        "_sio_readuniversal",
        "_sio_readtranslate",
        "_sio_decoder",
    )

    def __new__(cls, *args, **kwargs):
        self = super().__new__(cls)
        self._sio_chunks = []
        self._sio_buf = None
        self._sio_len = 0
        self._sio_pos = 0
        self._sio_closed = False
        self._sio_ok = False
        self._sio_readnl = None
        self._sio_writenl = None
        self._sio_readuniversal = False
        self._sio_readtranslate = False
        self._sio_decoder = None
        return self

    def __init__(self, initial_value="", newline="\n"):
        if newline is not None:
            if not isinstance(newline, str):
                raise TypeError(
                    "newline must be str or None, not %s"
                    % type(newline).__name__
                )
            if newline not in ("", "\n", "\r", "\r\n"):
                raise ValueError("illegal newline value: %r" % (newline,))
        if initial_value is not None and not isinstance(initial_value, str):
            raise TypeError(
                "initial_value must be str or None, not %s"
                % type(initial_value).__name__
            )

        self._sio_ok = False
        self._sio_readnl = newline
        self._sio_readuniversal = newline is None or newline == ""
        self._sio_readtranslate = newline is None
        self._sio_writenl = (
            newline if (newline is not None and newline.startswith("\r"))
            else None
        )
        if self._sio_readuniversal:
            self._sio_decoder = IncrementalNewlineDecoder(
                None, self._sio_readtranslate
            )
        else:
            self._sio_decoder = None

        self._sio_chunks = []
        self._sio_buf = None
        self._sio_len = 0
        self._sio_pos = 0
        self._sio_closed = False
        self._sio_ok = True

        if initial_value:
            self.write(initial_value)
            self._sio_pos = 0

    def _sio_check(self):
        if not self._sio_ok:
            raise ValueError("I/O operation on uninitialized object")
        if self._sio_closed:
            raise ValueError("I/O operation on closed file")

    def _checkClosed(self, msg=None):
        if not self._sio_ok:
            raise ValueError("I/O operation on uninitialized object")
        if self._sio_closed:
            raise ValueError(
                "I/O operation on closed file" if msg is None else msg
            )

    def _sio_realize(self):
        if self._sio_buf is None:
            self._sio_buf = "".join(self._sio_chunks)
            self._sio_chunks = None
        return self._sio_buf

    def readable(self):
        self._sio_check()
        return True

    def writable(self):
        self._sio_check()
        return True

    def seekable(self):
        self._sio_check()
        return True

    @property
    def closed(self):
        if not self._sio_ok:
            raise ValueError("I/O operation on uninitialized object")
        return self._sio_closed

    @property
    def line_buffering(self):
        self._sio_check()
        return False

    @property
    def newlines(self):
        self._sio_check()
        if self._sio_decoder is None:
            return None
        return self._sio_decoder.newlines

    def close(self):
        self._sio_closed = True
        self._sio_chunks = None
        self._sio_buf = None
        self._sio_len = 0
        self._sio_readnl = None
        self._sio_writenl = None
        self._sio_decoder = None

    def flush(self):
        self._sio_check()

    def getvalue(self):
        self._sio_check()
        if self._sio_buf is not None:
            return self._sio_buf
        if not self._sio_chunks:
            return ""
        if len(self._sio_chunks) > 1:
            self._sio_chunks = ["".join(self._sio_chunks)]
        return self._sio_chunks[0]

    def tell(self):
        self._sio_check()
        return self._sio_pos

    def seek(self, pos, whence=0):
        self._sio_check()
        pos = _ssize(pos)
        whence = _ssize(whence)
        if whence not in (0, 1, 2):
            raise ValueError(
                "Invalid whence (%i, should be 0, 1 or 2)" % whence
            )
        if whence == 0:
            if pos < 0:
                raise ValueError("Negative seek position %d" % pos)
        else:
            if pos != 0:
                raise OSError("Can't do nonzero cur-relative seeks")
            if whence == 1:
                pos = self._sio_pos
            else:
                pos = self._sio_len
        self._sio_pos = pos
        return pos

    def truncate(self, pos=None):
        self._sio_check()
        if pos is None:
            size = self._sio_pos
        else:
            size = _ssize(pos)
            if size < 0:
                raise ValueError("Negative size value %d" % size)
        if size < self._sio_len:
            if size == 0:
                self._sio_buf = None
                self._sio_chunks = []
                self._sio_len = 0
            else:
                buf = self._sio_realize()
                self._sio_buf = buf[:size]
                self._sio_len = size
        return size

    def write(self, s):
        if not self._sio_ok:
            raise ValueError("I/O operation on uninitialized object")
        if not isinstance(s, str):
            raise TypeError(
                "string argument expected, got '%s'" % type(s).__name__
            )
        if self._sio_closed:
            raise ValueError("I/O operation on closed file")
        orig_len = len(s)
        if orig_len == 0:
            return 0
        if self._sio_decoder is not None:
            decoded = self._sio_decoder.decode(s, True)
        else:
            decoded = s
        if self._sio_writenl is not None:
            decoded = decoded.replace("\n", self._sio_writenl)
        dlen = len(decoded)
        pos = self._sio_pos
        if pos >= self._sio_len:
            if self._sio_buf is not None:
                self._sio_chunks = [self._sio_buf] if self._sio_buf else []
                self._sio_buf = None
            if pos > self._sio_len:
                self._sio_chunks.append("\x00" * (pos - self._sio_len))
            self._sio_chunks.append(decoded)
            self._sio_pos = pos + dlen
            self._sio_len = self._sio_pos
            return orig_len
        buf = self._sio_realize()
        buf = buf[:pos] + decoded + buf[pos + dlen:]
        self._sio_buf = buf
        self._sio_len = len(buf)
        self._sio_pos = pos + dlen
        return orig_len

    def read(self, size=-1):
        self._sio_check()
        size = _size_or_none(size)
        avail = self._sio_len - self._sio_pos
        if avail <= 0:
            return ""
        if size is None or size < 0 or size > avail:
            size = avail
        if self._sio_buf is None and self._sio_pos == 0 and size == avail:
            res = "".join(self._sio_chunks)
            self._sio_pos = self._sio_len
            return res
        buf = self._sio_realize()
        start = self._sio_pos
        self._sio_pos = start + size
        return buf[start : start + size]

    def _sio_readline(self, limit):
        if self._sio_pos >= self._sio_len:
            return ""
        buf = self._sio_realize()
        start = self._sio_pos
        avail = self._sio_len - start
        if limit is None or limit < 0 or limit > avail:
            limit = avail
        end = start + limit
        if self._sio_readtranslate:
            idx = buf.find("\n", start, end)
            stop = idx + 1 if idx != -1 else end
        elif self._sio_readuniversal:
            i_n = buf.find("\n", start, end)
            i_r = buf.find("\r", start, end)
            if i_r != -1 and (i_n == -1 or i_r < i_n):
                if i_r + 1 < end and buf[i_r + 1] == "\n":
                    stop = i_r + 2
                else:
                    stop = i_r + 1
            elif i_n != -1:
                stop = i_n + 1
            else:
                stop = end
        else:
            nl = self._sio_readnl
            idx = buf.find(nl, start, end)
            stop = idx + len(nl) if idx != -1 else end
        self._sio_pos = stop
        return buf[start:stop]

    def readline(self, size=-1):
        self._sio_check()
        size = _size_or_none(size)
        return self._sio_readline(size)

    def __next__(self):
        self._sio_check()
        if type(self) is StringIO:
            line = self._sio_readline(-1)
        else:
            line = self.readline()
            if not isinstance(line, str):
                raise OSError(
                    "readline() should have returned a str object, not %r"
                    % type(line).__name__
                )
        if not line:
            raise StopIteration
        return line

    def __getstate__(self):
        self._sio_check()
        d = self.__dict__.copy() if self.__dict__ else None
        return (self.getvalue(), self._sio_readnl, self._sio_pos, d)

    def __setstate__(self, state):
        if self._sio_closed:
            raise ValueError("I/O operation on closed file")
        if not isinstance(state, tuple) or len(state) < 4:
            raise TypeError(
                "%s.__setstate__ argument should be 4-tuple, got %s"
                % (type(self).__name__, type(state).__name__)
            )
        initval, newline, pos, d = state[0], state[1], state[2], state[3]
        if initval is not None and not isinstance(initval, str):
            raise TypeError(
                "initial_value must be str or None, not %s"
                % type(initval).__name__
            )
        StringIO.__init__(self, None, newline)
        if initval is not None:
            self._sio_buf = initval
            self._sio_chunks = None
            self._sio_len = len(initval)
        if not isinstance(pos, int):
            raise TypeError(
                "third item of state must be an integer, got %s"
                % type(pos).__name__
            )
        if pos < 0:
            raise ValueError("position value cannot be negative")
        self._sio_pos = pos
        if d is not None:
            if not isinstance(d, dict):
                raise TypeError(
                    "fourth item of state should be a dict, got a %s"
                    % type(d).__name__
                )
            self.__dict__.update(d)

    def __repr__(self):
        return object.__repr__(self)

    def detach(self):
        self._unsupported("detach")


# --- open -----------------------------------------------------------------

def open(file, mode="r", buffering=-1, encoding=None, errors=None,
         newline=None, closefd=True, opener=None):
    """Open a file and return a stream.

    The stack is assembled from the bottom: a FileIO, then a buffer chosen by
    which of reading and writing was asked for, then -- unless the mode says
    binary -- a TextIOWrapper.  Every layer owns the one below it, so closing
    the top closes all of them.
    """
    if not isinstance(file, int):
        # Anything os.fspath() takes, which is what CPython's open() takes:
        # a str, a bytes, or an object with __fspath__.  The dunder is looked
        # up on the TYPE, as the protocol says -- an instance attribute named
        # __fspath__ is not a path.  os is not importable from here (it is
        # what imports this), so the lookup is done by hand.
        fspath = getattr(type(file), "__fspath__", None)
        if fspath is not None:
            file = fspath(file)
            if not isinstance(file, (str, bytes)):
                raise TypeError("expected __fspath__() to return str or bytes")
        if not isinstance(file, (str, bytes)):
            # CPython names the kinds it takes rather than showing the value:
            # "expected str, bytes or os.PathLike object, not float".  The old
            # wording here was _pyio's, and _pyio is not what `open` is.
            raise TypeError(
                "expected str, bytes or os.PathLike object, not %s"
                % type(file).__name__)
    if not isinstance(mode, str):
        raise TypeError("open() argument 'mode' must be str, not %s"
                        % type(mode).__name__)
    if not isinstance(buffering, int):
        raise TypeError("invalid buffering: %r" % buffering)
    if encoding is not None and not isinstance(encoding, str):
        raise TypeError("invalid encoding: %r" % encoding)
    if errors is not None and not isinstance(errors, str):
        raise TypeError("invalid errors: %r" % errors)

    modes = set(mode)
    if modes - set("axrwb+t") or len(mode) > len(modes):
        raise ValueError("invalid mode: %r" % mode)

    creating = "x" in modes
    reading = "r" in modes
    writing = "w" in modes
    appending = "a" in modes
    updating = "+" in modes
    text = "t" in modes
    binary = "b" in modes
    if text and binary:
        raise ValueError("can't have text and binary mode at once")
    if creating + reading + writing + appending > 1:
        raise ValueError("must have exactly one of create/read/write/append "
                         "mode")
    if not (creating or reading or writing or appending):
        raise ValueError("Must have exactly one of create/read/write/append "
                         "mode and at most one plus")
    if binary and encoding is not None:
        raise ValueError("binary mode doesn't take an encoding argument")
    if binary and errors is not None:
        raise ValueError("binary mode doesn't take an errors argument")
    if binary and newline is not None:
        raise ValueError("binary mode doesn't take a newline argument")
    if binary and buffering == 1:
        # Line buffering is a text idea; a binary stream would have to look
        # for newlines in the bytes to honour it.  CPython warns and carries
        # on rather than refusing, so the call still returns a stream.
        import warnings
        warnings.warn("line buffering (buffering=1) isn't supported in "
                      "binary mode, the default buffer size will be used",
                      RuntimeWarning, 2)

    raw_mode = ((creating and "x" or "")
                + (reading and "r" or "")
                + (writing and "w" or "")
                + (appending and "a" or "")
                + (updating and "+" or ""))

    if opener is None:
        raw = FileIO(file, raw_mode, closefd)
    else:
        # An opener is handed the path and the flags open() would have used,
        # and returns the descriptor to wrap.  CPython threads this through
        # FileIO itself; here it is done in the layer above, because the
        # callable is Python and _iocore is not.  Doing it at all matters:
        # tempfile.NamedTemporaryFile passes the DIRECTORY as `file` and an
        # opener that ignores it and returns a descriptor from mkstemp, so an
        # ignored opener opened the directory and raised IsADirectoryError.
        import posix
        import sys as _sys_audit
        if creating:
            flags = posix.O_CREAT | posix.O_EXCL | posix.O_WRONLY
        elif writing:
            flags = posix.O_CREAT | posix.O_TRUNC | posix.O_WRONLY
        elif appending:
            flags = posix.O_CREAT | posix.O_APPEND | posix.O_WRONLY
        else:
            flags = posix.O_RDONLY
        if updating:
            flags = (flags & ~(posix.O_RDONLY | posix.O_WRONLY)) | posix.O_RDWR
        _sys_audit.audit("open", file, raw_mode, flags | getattr(posix, "O_CLOEXEC", 0))
        fd = opener(file, flags)
        if not isinstance(fd, int):
            raise TypeError("expected integer from opener")
        if fd < 0:
            raise ValueError("opener returned %d" % fd)
        raw = FileIO(fd, raw_mode, closefd)
        # The name is what the caller asked for, not what the opener opened:
        # CPython reports the argument, and tempfile overwrites it afterwards
        # with the real path anyway.
        raw.name = file

    result = raw
    try:
        line_buffering = False
        if buffering == 1 or (buffering < 0 and raw.isatty()):
            buffering = -1
            line_buffering = True
        if buffering < 0:
            buffering = DEFAULT_BUFFER_SIZE
        if buffering == 0:
            if binary:
                return result
            raise ValueError("can't have unbuffered text I/O")

        if updating:
            buffer = BufferedRandom(raw, buffering)
        elif creating or writing or appending:
            buffer = BufferedWriter(raw, buffering)
        elif reading:
            buffer = BufferedReader(raw, buffering)
        else:
            raise ValueError("unknown mode: %r" % mode)
        result = buffer
        if binary:
            return result

        if encoding is None:
            import sys as _sys
            if _sys.flags.warn_default_encoding:
                import warnings
                warnings.warn(
                    "'encoding' argument not specified",
                    EncodingWarning,
                    2,
                )
            if _sys.flags.utf8_mode:
                encoding = "utf-8"
            else:
                import _locale
                encoding = _locale.getencoding() or "UTF-8"
        elif encoding == "locale":
            import _locale
            encoding = _locale.getencoding() or "UTF-8"
        text = TextIOWrapper(buffer, encoding, errors, newline,
                             line_buffering)
        result = text
        text.mode = mode
        return result
    except BaseException:
        result.close()
        raise


def open_code(path):
    """What the import system uses; a hook in CPython, plain here."""
    return open(path, "rb")


def _make_std_stream(fd, name, mode, is_read, encoding, errors,
                     unbuffered, force_line_buffering):
    import posix
    try:
        posix.fstat(fd)
    except OSError:
        return None
    raw = FileIO(fd, "rb" if is_read else "wb", closefd=False)
    raw.name = name
    if unbuffered:
        buf = BufferedReader(raw) if is_read else raw
        line_buffering = False
        write_through = True
    else:
        buf = BufferedReader(raw) if is_read else BufferedWriter(raw)
        line_buffering = True if force_line_buffering else raw.isatty()
        write_through = False
    text = TextIOWrapper(buf, encoding=encoding, errors=errors, newline=None,
                         line_buffering=line_buffering,
                         write_through=write_through)
    text.mode = mode
    return text


def _init_stdio():
    """Replace early bootstrap stdio streams with real _io.TextIOWrapper stacks."""
    import _impcore
    import _locale
    import posix
    import sys

    unbuffered = bool(getattr(_impcore, "_unbuffered", False))
    locale_enc = _locale.getencoding() or "utf-8"
    locale_norm = locale_enc.lower().replace("_", "-")
    is_posix_locale = locale_norm in ("ansi-x3.4-1968", "ascii", "us-ascii", "646")
    try:
        lc_ctype_name = _locale.setlocale(_locale.LC_CTYPE, None) or ""
    except Exception:
        lc_ctype_name = ""
    is_c_utf8_locale = lc_ctype_name in ("C.UTF-8", "C.utf8", "UTF-8")

    env_enc = None
    env_err = None
    if not sys.flags.ignore_environment:
        raw_ioenc = posix.environ.get(b"PYTHONIOENCODING")
        if raw_ioenc:
            ioenc = raw_ioenc.decode("ascii", "surrogateescape")
            if ":" in ioenc:
                e_part, err_part = ioenc.split(":", 1)
                if e_part:
                    env_enc = e_part
                if err_part:
                    env_err = err_part
            elif ioenc:
                env_enc = ioenc

    if env_enc:
        try:
            import codecs
            encoding = codecs.lookup(env_enc).name
        except Exception:
            encoding = env_enc
        default_errors = "strict"
    elif sys.flags.utf8_mode:
        encoding = "utf-8"
        default_errors = "surrogateescape"
    elif is_posix_locale:
        encoding = "ascii"
        default_errors = "surrogateescape"
    elif is_c_utf8_locale:
        encoding = "utf-8"
        default_errors = "surrogateescape"
    elif locale_norm == "utf-8":
        encoding = "utf-8"
        default_errors = "strict"
    else:
        encoding = locale_enc
        default_errors = "strict"

    errors = env_err if env_err else default_errors

    old_out = getattr(sys, "stdout", None)
    if old_out is not None and hasattr(old_out, "flush"):
        try:
            old_out.flush()
        except Exception:
            pass

    stdin_obj = _make_std_stream(0, "<stdin>", "r", True,
                                 encoding, errors, unbuffered, False)
    stdout_obj = _make_std_stream(1, "<stdout>", "w", False,
                                  encoding, errors, unbuffered, False)
    stderr_obj = _make_std_stream(2, "<stderr>", "w", False,
                                  encoding, "backslashreplace", unbuffered, True)

    sys.stdin = sys.__stdin__ = stdin_obj
    sys.stdout = sys.__stdout__ = stdout_obj
    sys.stderr = sys.__stderr__ = stderr_obj


# Wrap open and open_code as non-binding builtin_function_or_method objects so
# storing io.open as a class attribute (e.g. `class C: open = io.open`) does
# not bind `self` as its first argument, matching CPython's C _io module.
import _impcore as _impcore_mod
open = _impcore_mod._wrap_cfunc(open, "_io")
open_code = _impcore_mod._wrap_cfunc(open_code, "_io")
text_encoding = _impcore_mod._wrap_cfunc(text_encoding, "_io")
del _impcore_mod
