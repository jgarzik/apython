"""Which argument a builtin complains about when more than one is wrong, and
what it says."""
import array
import binascii
import hashlib
import struct
import types
import weakref
import zlib

nan = float("nan")


def t(s):
    try:
        print(s, "->", repr(eval(s))[:70])
    except Exception as e:
        print(s, type(e).__name__, e)


class Seq:
    def __iter__(self):
        return iter(("f", 1, 2, "text"))


for s in """\
zlib.compress(nan,2,3)
zlib.compress(b'',nan)
zlib.compress(b'',2,3)
zlib.compress(nan)
zlib.compress(b'',99)
zlib.decompress(nan,2)
zlib.decompress(b'',2)
zlib.decompress(b'',15,nan)
zlib.decompress(b'x',nan)
zlib.compressobj(nan)
zlib.compressobj(1,nan)
zlib.compressobj(1,8,nan)
zlib.compressobj(1,8,15,nan)
zlib.compressobj(1,8,15,8,nan)
zlib.compressobj(1,8,15,8,0,nan)
zlib.compressobj(1,8,99)
zlib.decompressobj(nan)
zlib.decompressobj(2,nan)
zlib.decompressobj(2,b'x')
zlib.decompressobj(2)
zlib.decompressobj(15,None)
zlib.crc32(nan)
zlib.adler32(b'',nan)
hashlib.new('x',nan)
hashlib.new('x',b'')
hashlib.new('md5',nan)
hashlib.new('md5','s')
hashlib.new(nan)
array.array('x',nan)
array.array('x',[1])
array.array('x','s')
array.array('x',b's')
array.array('b',nan)
array.array('x',array.array('b'))
array.array('x')
array.array('x',(1,))
bytes.hex(b'ab',nan,nan)
b'ab'.hex([1],nan)
b'ab'.hex([1],1)
b'ab'.hex('',1)
b'ab'.hex(nan,1)
b'ab'.hex(b'\xff',1)
bytearray(b'ab').hex([1],nan)
memoryview(b'ab').hex([1],nan)
binascii.hexlify(nan,[1])
binascii.hexlify(nan,':')
binascii.hexlify(b'ab',[1],nan)
binascii.hexlify(b'ab',[1])
binascii.hexlify(b'ab',5)
binascii.b2a_hex(nan,5)
int.from_bytes(nan,'x')
int.from_bytes('s','x')
int.from_bytes(b'',5)
int.from_bytes(nan,5)
int.from_bytes(nan)
int.from_bytes()
(5).to_bytes(1,'x')
(500).to_bytes(1,'x')
struct.Struct('x').pack_into()
struct.Struct('x').pack_into(bytearray(3))
struct.pack_into()
struct.pack_into('x')
struct.pack_into('x', bytearray(2))
struct.pack_into('zz')
binascii.hexlify(b'abc', ':', 0)
binascii.hexlify(b'abcde', '-', 2)
binascii.hexlify(b'abcde', '-', -2)
binascii.hexlify(b'abc', bytes_per_sep=nan)
b'abcde'.hex('-', -2)
b'abc'.hex(':', 0)
weakref.getweakrefcount()
weakref.getweakrefcount(1, 2)
weakref.getweakrefs()
weakref.getweakrefs(1, 2)
weakref.getweakrefcount(1)
weakref.getweakrefs(1.5)
SyntaxError('a', 1.5)
SyntaxError('a', None)
SyntaxError('a', (1, 2))
SyntaxError('a', [1] * 7)
SyntaxError('a', [1] * 5)
SyntaxError('a', ['f', 1, 2, 'text']).text
SyntaxError('a', ['f', 1, 2, 'text']).args
SyntaxError('a', Seq()).lineno
SyntaxError('a', 'wxyz').text
IndentationError('a', 5)
types.GenericAlias(5, int)
types.GenericAlias(1.5, (int, str))
types.GenericAlias(5, int).__origin__
types.GenericAlias(5, int).real
types.GenericAlias(5, int) == types.GenericAlias(5, int)
hash(types.GenericAlias(5, int)) == hash(types.GenericAlias(5, int))
types.GenericAlias(5, int)()
types.GenericAlias('x', int)[int]
types.GenericAlias(5, int).__mro_entries__(())
types.GenericAlias(5, int).__reduce__()"""\
        .split("\n"):
    t(s)
