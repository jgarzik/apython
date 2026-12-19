"""_sha1 - SHA-1.

FIPS 180-4's first algorithm, and the one `hashlib` reaches for by name.  It
is here for the same reason _sha2 is: `hashlib` will not give out a digest it
has no module for, and several of CPython's own Lib/ modules ask for one.
"""

from _iocore import _opaque_type

def _tobytes(data):
    """The bytes-like argument every update() and constructor takes.

    NOT `bytes(data)`: `bytes(100)` is a hundred zero bytes and `bytes([1])`
    is b"\\x01", so an int or a list passed where a message was meant became a
    legitimate-looking buffer instead of an error.  memoryview refuses an int,
    a list and a None, which is the set CPython refuses, with CPython's
    wording.
    """
    if isinstance(data, str):
        raise TypeError("Strings must be encoded before hashing")
    if isinstance(data, (bytes, bytearray)):
        return data
    try:
        return memoryview(data).tobytes()
    except TypeError:
        raise TypeError("object supporting the buffer API required") from None


class _Immutable(type):
    """CPython's hash types are C types with no settable attributes, and
    `test_hashlib.test_readonly_types` asserts it for every constructor it
    knows.  A plain Python class is mutable, so the refusal comes from here;
    instances are unaffected, it is the TYPE that is frozen.  Each of these
    modules carries its own copy because each has to import on its own.
    """

    def __setattr__(cls, name, value):
        raise TypeError("cannot set %r attribute of immutable type %r"
                        % (name, cls.__name__))

    def __delattr__(cls, name):
        raise TypeError("cannot delete %r attribute of immutable type %r"
                        % (name, cls.__name__))


_M32 = 0xFFFFFFFF


def _rotl(x, n):
    return ((x << n) | (x >> (32 - n))) & _M32


@_opaque_type
class SHA1Type(metaclass=_Immutable):
    name = "sha1"
    block_size = 64
    digest_size = 20

    def __new__(cls, *args, **kwargs):
        raise TypeError("cannot create '_sha1.sha1' instances")

    @classmethod
    def _create(cls):
        self = object.__new__(cls)
        self._h = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
        self._buf = b""
        self._len = 0
        return self

    def update(self, data):
        data = _tobytes(data)
        self._len += len(data)
        buf = self._buf + data
        n = len(buf) - (len(buf) % 64)
        for i in range(0, n, 64):
            self._compress(buf[i:i + 64])
        self._buf = buf[n:]

    def _compress(self, block):
        w = list(int.from_bytes(block[i:i + 4], "big") for i in range(0, 64, 4))
        for i in range(16, 80):
            w.append(_rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1))
        a, b, c, d, e = self._h
        for i in range(80):
            if i < 20:
                f = (b & c) | (~b & _M32 & d)
                k = 0x5A827999
            elif i < 40:
                f = b ^ c ^ d
                k = 0x6ED9EBA1
            elif i < 60:
                f = (b & c) | (b & d) | (c & d)
                k = 0x8F1BBCDC
            else:
                f = b ^ c ^ d
                k = 0xCA62C1D6
            t = (_rotl(a, 5) + f + e + k + w[i]) & _M32
            e, d, c, b, a = d, c, _rotl(b, 30), a, t
        self._h = [(x + y) & _M32 for x, y in zip(self._h, (a, b, c, d, e))]

    def copy(self):
        other = SHA1Type._create()
        other._h = list(self._h)
        other._buf = self._buf
        other._len = self._len
        return other

    def digest(self):
        clone = self.copy()
        block = clone._buf + b"\x80"
        while len(block) % 64 != 56:
            block += b"\0"
        block += ((clone._len * 8) & ((1 << 64) - 1)).to_bytes(8, "big")
        for i in range(0, len(block), 64):
            clone._compress(block[i:i + 64])
        return b"".join(x.to_bytes(4, "big") for x in clone._h)

    def hexdigest(self):
        return self.digest().hex()


type.__setattr__(SHA1Type, "__name__", "sha1")
type.__setattr__(SHA1Type, "__qualname__", "sha1")


def sha1(data=b"", *, usedforsecurity=True):
    obj = SHA1Type._create()
    # Unconditional: a FALSY non-buffer -- None or 0 -- has to be refused too,
    # and `if data:` skipped the check entirely for both.
    obj.update(data)
    return obj

import _impcore
_impcore._as_builtins(globals())
del _impcore
