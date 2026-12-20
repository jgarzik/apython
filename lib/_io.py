"""_io - the streams module, assembled from its native core and thin Python glue.

CPython implements all of _io in C.  Here the performance-critical concrete
stream classes (FileIO, BytesIO, StringIO, BufferedReader, BufferedWriter,
BufferedRandom, IncrementalNewlineDecoder, TextIOWrapper) and the ABC base
types live in assembly in the builtin module _iocore, while this file supplies
cold glue (open, open_code, text_encoding, _init_stdio, BufferedRWPair,
cold codec/encoding validation helpers, and generic base-class method pushdowns
for custom user subclasses of IOBase/RawIOBase/BufferedIOBase/TextIOBase).

The split is an implementation detail invisible from outside: the types built
in _iocore already report _io as their __module__, and CPython's Lib/io.py
imports every name it needs from here unchanged.
"""


import _codecs
import _iocore
import abc as _abc
import sys as _sys

from _iocore import (BlockingIOError, BufferedRandom, BufferedReader,
                     BufferedWriter, BytesIO, DEFAULT_BUFFER_SIZE, FileIO,
                     IncrementalNewlineDecoder, StringIO, TextIOWrapper,
                     UnsupportedOperation, _BufferedIOBase, _BytesIOBuffer,
                     _IOBase, _RawIOBase, _TextIOBase)

_SEEK_SET = 0
_SEEK_CUR = 1
_SEEK_END = 2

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


def _resolve_text_config(encoding, errors):
    """Validate and resolve (encoding, errors) for TextIOWrapper.__init__/reconfigure."""
    if encoding is None:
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
    return (encoding, errors)


def _resolve_reconfigure_config(encoding, errors):
    """Validate and resolve (encoding, errors) for TextIOWrapper.reconfigure()."""
    if not isinstance(encoding, str):
        raise TypeError(
            "reconfigure() argument 'encoding' must be str or None, not %s"
            % type(encoding).__name__
        )
    if encoding == "locale":
        import _locale
        encoding = _locale.getencoding() or "utf-8"
    else:
        encoding.encode("utf-8")
    if errors is None:
        errors = "strict"
    elif not isinstance(errors, str):
        raise TypeError(
            "reconfigure() argument 'errors' must be str or None, not %s"
            % type(errors).__name__
        )
    else:
        errors.encode("utf-8")
        if _sys.flags.dev_mode:
            _codecs.lookup_error(errors)
    _validate_text_encoding(encoding.split("\x00", 1)[0])
    return (encoding, errors)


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

class _IOBasePy(_iocore._IOBase, metaclass=_abc.ABCMeta):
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


_push_down(_IOBasePy, _iocore._IOBase)


class _RawIOBasePy(_iocore._RawIOBase, _IOBasePy):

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


_push_down(_RawIOBasePy, _iocore._RawIOBase)


class _BufferedIOBasePy(_iocore._BufferedIOBase, _IOBasePy):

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


_push_down(_BufferedIOBasePy, _iocore._BufferedIOBase)


@_iocore._opaque_base_type
class BufferedRWPair(_BufferedIOBase):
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


class _TextIOBasePy(_iocore._TextIOBase, _IOBasePy):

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


_push_down(_TextIOBasePy, _iocore._TextIOBase)
del _IOBasePy, _RawIOBasePy, _BufferedIOBasePy, _TextIOBasePy, _abc


# --- open -----------------------------------------------------------------

def _kind(value):
    """What an argument error calls the type of a value."""
    return "None" if value is None else type(value).__name__


def _check_text(value):
    """Refuse a str that has no C string, as an argument that becomes one."""
    value.encode("utf-8")
    if "\x00" in value:
        raise ValueError("embedded null character")



def open(file, mode="r", buffering=-1, encoding=None, errors=None,
         newline=None, closefd=True, opener=None):
    """Open a file and return a stream.

    The stack is assembled from the bottom: a FileIO, then a buffer chosen by
    which of reading and writing was asked for, then -- unless the mode says
    binary -- a TextIOWrapper.  Every layer owns the one below it, so closing
    the top closes all of them.
    """
    if not isinstance(mode, str):
        raise TypeError("open() argument 'mode' must be str, not %s"
                        % _kind(mode))
    _check_text(mode)
    buffering = _ssize(buffering)
    if not -2**31 <= buffering < 2**31:
        raise OverflowError("Python int too large to convert to C int")
    for name, value in (("encoding", encoding), ("errors", errors),
                        ("newline", newline)):
        if value is not None:
            if not isinstance(value, str):
                raise TypeError("open() argument %r must be str or None, "
                                "not %s" % (name, _kind(value)))
            _check_text(value)
    closefd = bool(closefd)

    if not isinstance(file, int):
        # Anything os.fspath() takes, which is what CPython's open() takes:
        # a str, a bytes, or an object with __fspath__.  The dunder is looked
        # up on the TYPE, as the protocol says -- an instance attribute named
        # __fspath__ is not a path.  os is not importable from here (it is
        # what imports this), so the lookup is done by hand.
        fspath = getattr(type(file), "__fspath__", None)
        if fspath is not None:
            path = fspath(file)
            if not isinstance(path, (str, bytes)):
                raise TypeError("expected %s.__fspath__() to return str or "
                                "bytes, not %s" % (type(file).__name__,
                                                   type(path).__name__))
            file = path
        if not isinstance(file, (str, bytes)):
            # CPython names the kinds it takes rather than showing the value:
            # "expected str, bytes or os.PathLike object, not float".  The old
            # wording here was _pyio's, and _pyio is not what `open` is.
            raise TypeError(
                "expected str, bytes or os.PathLike object, not %s"
                % type(file).__name__)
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

    if opener is None or not closefd or isinstance(file, int):
        # A descriptor needs no opener, and a name refuses closefd=False.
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


import _impcore
_impcore._as_builtins(globals())
del _impcore

for _tp in (_IOBase, _RawIOBase, _BufferedIOBase, _TextIOBase,
            FileIO, BytesIO, StringIO, BufferedReader, BufferedWriter,
            BufferedRandom, BufferedRWPair, IncrementalNewlineDecoder,
            TextIOWrapper):
    _iocore._freeze_type(_tp)
del _tp
