"""_struct - packing and unpacking binary layouts.

CPython puts this in C for speed.  Here it is Python over `int.to_bytes` and
`int.from_bytes`, which do the integer half exactly; the float codes go
through `math.frexp` and `math.ldexp`, which is enough to build and take
apart an IEEE-754 word without a bit-level primitive.

The format language is CPython's, including the two alignment rules: `@`
(the default) pads each field to its natural alignment, and `<`, `>`, `=` and
`!` do not pad at all.
"""

import math
import sys

__all__ = ["calcsize", "pack", "pack_into", "unpack", "unpack_from",
           "iter_unpack", "Struct", "error"]


class error(Exception):
    """struct.error"""


# code -> (size, alignment, kind), where kind is one of
# 'x' pad, 'i' signed int, 'u' unsigned int, 'f' float, 'b' bool,
# 'c' one char, 's' bytes, 'p' pascal string
_TABLE = {
    'x': (1, 1, 'x'),
    'c': (1, 1, 'c'),
    'b': (1, 1, 'i'),
    'B': (1, 1, 'u'),
    '?': (1, 1, 'b'),
    'h': (2, 2, 'i'),
    'H': (2, 2, 'u'),
    'i': (4, 4, 'i'),
    'I': (4, 4, 'u'),
    'l': (4, 4, 'i'),
    'L': (4, 4, 'u'),
    'q': (8, 8, 'i'),
    'Q': (8, 8, 'u'),
    'e': (2, 2, 'f'),
    'f': (4, 4, 'f'),
    'd': (8, 8, 'f'),
    's': (1, 1, 's'),
    'p': (1, 1, 'p'),
    'P': (8, 8, 'u'),
    'n': (8, 8, 'i'),
    'N': (8, 8, 'u'),
}

# Native mode widens the C types to what this platform actually has.
_NATIVE = {
    'l': (8, 8, 'i'),
    'L': (8, 8, 'u'),
    'P': (8, 8, 'u'),
}

_BYTE_ORDERS = {
    '@': ('little', True),
    '=': ('little', False),
    '<': ('little', False),
    '>': ('big', False),
    '!': ('big', False),
}


def _parse(fmt):
    """(str_fmt, byteorder, [(code, count, size, align, kind), ...], total_size)."""
    if isinstance(fmt, (bytes, bytearray)):
        try:
            fmt = fmt.decode('ascii')
        except UnicodeDecodeError:
            raise UnicodeDecodeError('ascii', bytes(fmt), 0, len(fmt),
                                     'struct format must be ASCII') from None
    if not isinstance(fmt, str):
        raise TypeError("Struct() argument 1 must be a str or bytes object, "
                        "not %s" % (type(fmt).__name__,))
    if '\x00' in fmt:
        raise error("embedded null character")
    native = True
    order = 'little'
    i = 0
    if fmt and fmt[0] in _BYTE_ORDERS:
        order, native = _BYTE_ORDERS[fmt[0]]
        i = 1
    if fmt[:1] == '@' or i == 0:
        native = True

    items = []
    size = 0
    n = len(fmt)
    maxsz = sys.maxsize
    while i < n:
        c = fmt[i]
        if c in ' \t\n\r\f\v':
            i += 1
            continue
        count = None
        start = i
        while i < n and '0' <= fmt[i] <= '9':
            i += 1
        if i > start:
            count = int(fmt[start:i])
            if count > maxsz:
                raise error("total struct size too long")
        if i >= n:
            raise error("repeat count given without format specifier")
        c = fmt[i]
        i += 1
        if c not in _TABLE:
            if c in _BYTE_ORDERS:
                raise error("bad char in struct format")
            raise error("bad char in struct format")
        csize, calign, kind = _TABLE[c]
        if native and c in _NATIVE:
            csize, calign, kind = _NATIVE[c]
        if c in ('n', 'N', 'P') and not native:
            # These three are native-only: their width is the platform's, so
            # there is nothing for a byte order to mean.
            raise error("bad char in struct format")
        if count is None:
            count = 1
        if native and calign > 1:
            pad = (-size) % calign
            if pad:
                if size + pad > maxsz:
                    raise error("total struct size too long")
                items.append(('x', pad, 1, 1, 'x'))
                size += pad
        if kind in ('s', 'p'):
            if size + count > maxsz:
                raise error("total struct size too long")
            items.append((c, count, count, 1, kind))
            size += count
        else:
            add = csize * count
            if size + add > maxsz:
                raise error("total struct size too long")
            items.append((c, count, csize, calign, kind))
            size += add
    return fmt, order, items, size


# -- IEEE-754, without a bit-level primitive ---------------------------------
_FLOAT_CODES = {2: 'e', 4: 'f', 8: 'd'}

_FLOAT_FORMATS = {
    2: (5, 10, 15),      # half:   exponent bits, mantissa bits, bias
    4: (8, 23, 127),     # single
    8: (11, 52, 1023),   # double
}


def _float_to_bits(x, size):
    ebits, mbits, bias = _FLOAT_FORMATS[size]
    x = float(x)
    sign = 0
    if math.copysign(1.0, x) < 0:
        sign = 1
        x = -x
    if math.isnan(x):
        return (sign << (ebits + mbits)) | (((1 << ebits) - 1) << mbits) \
            | (1 << (mbits - 1))
    if math.isinf(x):
        return (sign << (ebits + mbits)) | (((1 << ebits) - 1) << mbits)
    if x == 0.0:
        return sign << (ebits + mbits)

    m, e = math.frexp(x)          # x == m * 2**e, 0.5 <= m < 1
    e -= 1                        # so that 1 <= m*2 < 2
    m *= 2.0
    if e < 1 - bias:
        # Subnormal: no implicit leading one, and the exponent is pinned.
        frac = int(round(math.ldexp(m, mbits + e + bias - 1)))
        if frac >= (1 << mbits):
            # Rounding carried into the smallest normal.
            return (sign << (ebits + mbits)) | (1 << mbits)
        return (sign << (ebits + mbits)) | frac
    frac = int(round(math.ldexp(m - 1.0, mbits)))
    if frac == (1 << mbits):
        frac = 0
        e += 1
    if e + bias >= (1 << ebits) - 1:
        raise OverflowError("float too large to pack with %s format"
                            % (_FLOAT_CODES[size],))
    return (sign << (ebits + mbits)) | ((e + bias) << mbits) | frac


def _bits_to_float(bits, size):
    ebits, mbits, bias = _FLOAT_FORMATS[size]
    sign = (bits >> (ebits + mbits)) & 1
    exp = (bits >> mbits) & ((1 << ebits) - 1)
    frac = bits & ((1 << mbits) - 1)
    if exp == (1 << ebits) - 1:
        if frac:
            return float('nan')
        return float('-inf') if sign else float('inf')
    if exp == 0:
        value = math.ldexp(frac, 1 - bias - mbits)
    else:
        value = math.ldexp(frac + (1 << mbits), exp - bias - mbits)
    return -value if sign else value


def _check_int(v, code):
    if isinstance(v, bool):
        return int(v)
    if isinstance(v, int):
        return v
    if hasattr(v, '__index__'):
        return v.__index__()
    raise error("required argument is not an integer")


def _pack_one(order, code, size, kind, v):
    if kind == 'i' or kind == 'u':
        v = _check_int(v, code)
        signed = kind == 'i'
        lo = -(1 << (size * 8 - 1)) if signed else 0
        hi = (1 << (size * 8 - 1)) - 1 if signed else (1 << (size * 8)) - 1
        if v < lo or v > hi:
            raise error("'%s' format requires %d <= number <= %d"
                        % (code, lo, hi))
        return v.to_bytes(size, order, signed=signed)
    if kind == 'b':
        return (b'\x01' if v else b'\x00')
    if kind == 'f':
        try:
            bits = _float_to_bits(v, size)
        except (TypeError, ValueError):
            raise error("required argument is not a float") from None
        return bits.to_bytes(size, order)
    if kind == 'c':
        if not isinstance(v, (bytes, bytearray)) or len(v) != 1:
            raise error("char format requires a bytes object of length 1")
        return bytes(v)
    raise error("bad char in struct format")


def _unpack_one(order, code, size, kind, chunk):
    if kind == 'i' or kind == 'u':
        return int.from_bytes(chunk, order, signed=(kind == 'i'))
    if kind == 'b':
        return chunk[0] != 0
    if kind == 'f':
        return _bits_to_float(int.from_bytes(chunk, order), size)
    if kind == 'c':
        return bytes(chunk)
    raise error("bad char in struct format")


class _UnpackIterator:
    """Iterator returned by Struct.iter_unpack()."""

    __slots__ = ("_struct", "_mv", "_pos", "_end")

    def __init__(self, st, buffer):
        self._mv = None
        if st.size == 0:
            raise error("cannot iteratively unpack with a struct of length 0")
        mv = memoryview(buffer)
        if mv.format != 'B' or mv.ndim != 1:
            mv2 = mv.cast('B')
            mv.release()
            mv = mv2
        nbytes = len(mv)
        if nbytes % st.size:
            mv.release()
            raise error("iterative unpacking requires a buffer of a multiple "
                        "of %d bytes" % (st.size,))
        self._struct = st
        self._mv = mv
        self._pos = 0
        self._end = nbytes

    def _release(self):
        mv = getattr(self, "_mv", None)
        if mv is not None:
            self._mv = None
            mv.release()

    def __del__(self):
        self._release()

    def __iter__(self):
        return self

    def __next__(self):
        mv = self._mv
        pos = self._pos
        if mv is None or pos >= self._end:
            self._release()
            raise StopIteration
        sz = self._struct.size
        self._pos = pos + sz
        return self._struct._unpack_from(mv[pos:pos + sz].tobytes(), 0)

    def __length_hint__(self):
        if self._mv is None:
            return 0
        return (self._end - self._pos) // self._struct.size


class Struct:
    """A compiled format.  CPython caches these; so does struct.py above."""

    __slots__ = ("format", "size", "_order", "_items")

    def __init__(self, format):
        self.format, self._order, self._items, self.size = _parse(format)

    def pack(self, *args, **kwargs):
        if kwargs:
            raise TypeError("Struct.pack() takes no keyword arguments")
        out = []
        i = 0
        for code, count, size, align, kind in self._items:
            if kind == 'x':
                out.append(b'\x00' * count)
                continue
            if kind == 's':
                if i >= len(args):
                    raise error("pack expected %d items for packing (got %d)"
                                % (self._nargs(), len(args)))
                v = args[i]
                i += 1
                if not isinstance(v, (bytes, bytearray)):
                    raise error("argument for 's' must be a bytes object")
                v = bytes(v[:count])
                out.append(v + b'\x00' * (count - len(v)))
                continue
            if kind == 'p':
                if i >= len(args):
                    raise error("pack expected %d items for packing (got %d)"
                                % (self._nargs(), len(args)))
                v = args[i]
                i += 1
                if not isinstance(v, (bytes, bytearray)):
                    raise error("argument for 'p' must be a bytes object")
                if count == 0:
                    continue
                payload = bytes(v[:count - 1])
                n = len(payload) if len(payload) <= 255 else 255
                out.append(bytes([n]) + payload
                           + b'\x00' * (count - 1 - len(payload)))
                continue
            for _ in range(count):
                if i >= len(args):
                    raise error("pack expected %d items for packing (got %d)"
                                % (self._nargs(), len(args)))
                out.append(_pack_one(self._order, code, size, kind, args[i]))
                i += 1
        if i != len(args):
            raise error("pack expected %d items for packing (got %d)"
                        % (self._nargs(), len(args)))
        return b''.join(out)

    def _nargs(self):
        n = 0
        for code, count, size, align, kind in self._items:
            if kind == 'x':
                continue
            if kind in ('s', 'p'):
                n += 1
            else:
                n += count
        return n

    def pack_into(self, buffer, offset, *args):
        mv = memoryview(buffer)
        if mv.readonly:
            raise TypeError("argument must be read-write bytes-like object, "
                            "not %s" % (type(buffer).__name__,))
        bmv = mv.cast('B') if (mv.format != 'B' or mv.ndim != 1) else mv
        data = self.pack(*args)
        buflen = len(bmv)
        orig_offset = offset
        if offset < 0:
            offset += buflen
        if offset < 0:
            raise error("offset %d out of range for %d-byte buffer"
                        % (orig_offset, buflen))
        if offset + len(data) > buflen:
            if orig_offset < 0:
                raise error("no space to pack %d bytes at offset %d"
                            % (len(data), orig_offset))
            raise error("pack_into requires a buffer of at least %d bytes for "
                        "packing %d bytes at offset %d (actual buffer size is "
                        "%d)" % (offset + len(data), len(data), offset,
                                 buflen))
        bmv[offset:offset + len(data)] = data

    def unpack(self, buffer):
        mv = memoryview(buffer)
        bmv = mv.cast('B') if (mv.format != 'B' or mv.ndim != 1) else mv
        if len(bmv) != self.size:
            raise error("unpack requires a buffer of %d bytes" % (self.size,))
        return self._unpack_from(bmv.tobytes(), 0)

    def unpack_from(self, buffer, offset=0):
        mv = memoryview(buffer)
        bmv = mv.cast('B') if (mv.format != 'B' or mv.ndim != 1) else mv
        buflen = len(bmv)
        orig_offset = offset
        if offset < 0:
            offset += buflen
        if offset < 0:
            raise error("offset %d out of range for %d-byte buffer"
                        % (orig_offset, buflen))
        if buflen - offset < self.size:
            if orig_offset < 0:
                raise error("not enough data to unpack %d bytes at offset %d"
                            % (self.size, orig_offset))
            raise error("unpack_from requires a buffer of at least %d bytes "
                        "for unpacking %d bytes at offset %d (actual buffer "
                        "size is %d)"
                        % (self.size + orig_offset, self.size, orig_offset,
                           buflen))
        return self._unpack_from(bmv.tobytes(), offset)

    def _unpack_from(self, buffer, offset):
        if not isinstance(buffer, bytes):
            buffer = bytes(buffer)
        out = []
        pos = offset
        for code, count, size, align, kind in self._items:
            if kind == 'x':
                pos += count
                continue
            if kind == 's':
                out.append(buffer[pos:pos + count])
                pos += count
                continue
            if kind == 'p':
                if count == 0:
                    out.append(b'')
                    continue
                n = buffer[pos]
                if n > count - 1:
                    n = count - 1
                out.append(buffer[pos + 1:pos + 1 + n])
                pos += count
                continue
            for _ in range(count):
                out.append(_unpack_one(self._order, code, size, kind,
                                       buffer[pos:pos + size]))
                pos += size
        return tuple(out)

    def iter_unpack(self, buffer):
        return _UnpackIterator(self, buffer)


_cache = {}


def _compile(fmt):
    key = fmt if not isinstance(fmt, (bytes, bytearray)) else bytes(fmt)
    try:
        s = _cache.get(key)
    except TypeError:
        return Struct(fmt)
    if s is None:
        s = Struct(fmt)
        if len(_cache) >= 100:
            _cache.clear()
        _cache[key] = s
    return s


def _clearcache():
    _cache.clear()


def calcsize(fmt):
    return _compile(fmt).size


def pack(*args, **kwargs):
    if kwargs:
        raise TypeError("_struct.pack() takes no keyword arguments")
    if not args:
        raise TypeError("pack expected at least 1 argument, got 0")
    return _compile(args[0]).pack(*args[1:])


def pack_into(*args, **kwargs):
    if kwargs:
        raise TypeError("_struct.pack_into() takes no keyword arguments")
    if len(args) < 3:
        raise TypeError("pack_into expected at least 3 arguments, got %d" % len(args))
    return _compile(args[0]).pack_into(args[1], args[2], *args[3:])


def unpack(fmt, buffer):
    return _compile(fmt).unpack(buffer)


def unpack_from(fmt, buffer, offset=0):
    return _compile(fmt).unpack_from(buffer, offset)


def iter_unpack(fmt, buffer):
    return _compile(fmt).iter_unpack(buffer)
