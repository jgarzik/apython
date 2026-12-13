import array
import binascii
import doctest
import functools
import sys
import types

# Built-in function metadata, distinct aliases, and doctest wrapped-C behavior
assert isinstance(binascii.b2a_hex, types.BuiltinFunctionType)
assert isinstance(binascii.a2b_hex, types.BuiltinFunctionType)
assert binascii.b2a_hex.__name__ == "b2a_hex"
assert binascii.hexlify.__name__ == "hexlify"
assert binascii.a2b_hex.__name__ == "a2b_hex"
assert binascii.unhexlify.__name__ == "unhexlify"
assert binascii.b2a_hex is not binascii.hexlify
assert binascii.a2b_hex is not binascii.unhexlify
assert binascii.b2a_hex.__module__ == "binascii"
assert issubclass(binascii.Error, ValueError)
assert issubclass(binascii.Incomplete, Exception)

@functools.wraps(binascii.b2a_hex)
def _wrapped_hex(*a, **k):
    return binascii.b2a_hex(*a, **k)

if sys.version_info >= (3, 12, 4):
    _dt = doctest.DocTestFinder(exclude_empty=False).find(_wrapped_hex)
    assert len(_dt) == 1 and _dt[0].lineno is None and _dt[0].name == "b2a_hex"

# b2a_hex / hexlify with separators, negative/zero bytes_per_sep, kwargs, errors
assert binascii.b2a_hex(b"") == b""
assert binascii.b2a_hex(b"", ":") == b""
assert binascii.b2a_hex(b"\x01\x02\x03\x04\x05", ":", 2) == b"01:0203:0405"
assert binascii.b2a_hex(b"\x01\x02\x03\x04\x05", b":", -2) == b"0102:0304:05"
assert binascii.b2a_hex(b"\x01\x02\x03", ":", 0) == b"010203"
assert binascii.b2a_hex(data=b"\xab\xcd", sep="-", bytes_per_sep=1) == b"ab-cd"
assert binascii.b2a_hex(b"ab", "\x80") == b"61\x8062"
assert binascii.b2a_hex(b"ab", "\xff") == b"61\xff62"
assert binascii.b2a_hex(b"ab", b"\x80") == b"61\x8062"

for bad_sep, exc_type in [
    ("ab", ValueError),
    (b"", ValueError),
    ("\u0100", ValueError),
    ([1], TypeError),
    (123, TypeError),
]:
    try:
        binascii.b2a_hex(b"ab", bad_sep)
    except exc_type:
        pass
    else:
        raise AssertionError(f"expected {exc_type.__name__} for sep={bad_sep!r}")

# a2b_base64 fast quad path + slow path transitions + large slack shrink
raw = bytes(range(256)) * 3 + b"xy"
enc = binascii.b2a_base64(raw, newline=False)
assert binascii.a2b_base64(enc) == raw
assert binascii.a2b_base64(enc.decode("ascii")) == raw
assert binascii.a2b_base64(enc, strict_mode=True) == raw
# Whitespace / junk interleaved with clean quads and large output slack
noisy = b"   \n\t" + enc[:8] + b"---" + enc[8:] + b"!" * 200
assert binascii.a2b_base64(noisy) == raw
# Concatenated lines stop at first complete padded quad
assert binascii.a2b_base64(b"YQ==YWJj") == b"a"

# crc32 and crc_hqx with negative and >64-bit seeds
for seed in (0, -1, -(1 << 100) + 7, (1 << 100) + 0x12345678):
    c32 = binascii.crc32(b"hello world", seed)
    assert 0 <= c32 <= 0xffffffff
    assert c32 == binascii.crc32(b"hello world", seed & 0xffffffff)
    chq = binascii.crc_hqx(b"hello world", seed)
    assert 0 <= chq <= 0xffff
    assert chq == binascii.crc_hqx(b"hello world", seed & 0xffff)

# Large buffer (>4 KiB) exercises crc32 thread-detach chunked path
big = b"apython!" * 1024
assert binascii.crc32(big) == binascii.crc32(bytearray(big))
assert binascii.crc32(memoryview(big)) == binascii.crc32(array.array("B", big))

# b2a_uu / a2b_uu backtick and boundary lengths
for n in (0, 1, 2, 3, 44, 45):
    sample = bytes((i * 17) & 0xff for i in range(n))
    for bt in (False, True):
        u = binascii.b2a_uu(sample, backtick=bt)
        assert binascii.a2b_uu(u) == sample

print("OK")
