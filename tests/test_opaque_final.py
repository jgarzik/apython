"""Objects over a C library's handle: which types may be subclassed, and that
no subclass makes one copyable, which would share the handle."""
import _blake2
import _bz2
import _contextvars
import _hashlib
import _lzma
import _md5
import _sha1
import _sha2
import _sha3
import _sqlite3
import copy
import mmap
import pickle
import pyexpat
import select
import sqlite3
import ssl
import zlib

print("final")
final = [
    _bz2.BZ2Compressor, _bz2.BZ2Decompressor,
    _lzma.LZMACompressor, _lzma.LZMADecompressor,
    type(zlib.compressobj()), type(zlib.decompressobj()),
    zlib._ZlibDecompressor,
    _blake2.blake2b, _blake2.blake2s,
    _md5.MD5Type, _sha1.SHA1Type,
    _sha2.SHA224Type, _sha2.SHA256Type, _sha2.SHA384Type, _sha2.SHA512Type,
    _sha3.sha3_224, _sha3.sha3_256, _sha3.sha3_384, _sha3.sha3_512,
    _sha3.shake_128, _sha3.shake_256,
    _hashlib.HMAC,
    _contextvars.Context, _contextvars.ContextVar, _contextvars.Token,
    select.epoll, type(select.poll()),
    pyexpat.XMLParserType,
    ssl.MemoryBIO, ssl.SSLSession,
    sqlite3.Blob, sqlite3.PrepareProtocol,
]
for cls in final:
    try:
        type("Sub", (cls,), {})
    except TypeError as e:
        print(e)
    else:
        print("subclassed", cls)


class Mixin:
    pass


def variants(base):
    class Plain(base):
        pass

    class Mixed(Mixin, base):
        pass

    class MixedTwice(Mixin, Plain):
        pass
    return Plain, Mixed, MixedTwice


def attempt(label, fn, *args):
    try:
        fn(*args)
    except TypeError as e:
        print(label, e)
    else:
        print(label, "allowed")


print("subclasses")
for base, args in ((sqlite3.Connection, (":memory:",)),
                   (ssl.SSLContext, (ssl.PROTOCOL_TLS_CLIENT,)),
                   (mmap.mmap, (-1, 100))):
    for cls in variants(base):
        obj = cls(*args)
        name = base.__name__ + " " + cls.__name__
        attempt(name + " copy", copy.copy, obj)
        for proto in (2, 5):
            attempt(name + " %d" % proto, obj.__reduce_ex__, proto)
        if hasattr(obj, "close"):
            obj.close()
