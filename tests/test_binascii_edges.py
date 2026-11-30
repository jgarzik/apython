import array
import binascii

# 1. Buffer protocol support (array('B', ...)) and C-contiguity enforcement
arr = array.array("B", b"hello")
assert binascii.hexlify(arr) == b"68656c6c6f"
assert binascii.unhexlify(array.array("B", b"68656c6c6f")) == b"hello"
assert binascii.b2a_base64(arr) == b"aGVsbG8=\n"
assert binascii.a2b_base64(array.array("B", b"aGVsbG8=\n")) == b"hello"
assert binascii.crc32(arr) == binascii.crc32(b"hello")
assert binascii.crc_hqx(arr, 0) == binascii.crc_hqx(b"hello", 0)

non_contig = memoryview(bytearray(b"noncontig"))[::-2]
for fn in (binascii.b2a_hex, binascii.b2a_base64, binascii.crc32,
           binascii.b2a_qp, binascii.b2a_uu):
    try:
        fn(non_contig)
    except BufferError:
        pass
    else:
        raise AssertionError(f"{fn.__name__} did not raise BufferError")

# 2. b2a_* / hexlify / crc* reject str with TypeError
for fn in (binascii.b2a_hex, binascii.hexlify, binascii.b2a_base64,
           binascii.b2a_qp, binascii.b2a_uu, binascii.crc32):
    try:
        fn("test")
    except TypeError:
        pass
    else:
        raise AssertionError(f"{fn.__name__}('test') did not raise TypeError")

# 3. crc_hqx requires 2 args
try:
    binascii.crc_hqx(b"")
except TypeError:
    pass
else:
    raise AssertionError("crc_hqx(b'') did not raise TypeError")

# 4. a2b_uu edge cases
assert binascii.a2b_uu(b"\x7f") == b"\x00" * 31
assert binascii.a2b_uu(b"\x80") == b"\x00" * 32
assert binascii.a2b_uu(b"\xff") == b"\x00" * 31
for bad in (b"\xff\x00", b"!!!!"):
    try:
        binascii.a2b_uu(bad)
    except binascii.Error:
        pass
    else:
        raise AssertionError(f"a2b_uu({bad!r}) did not raise Error")

# 5. a2b_qp and b2a_qp edge cases
assert binascii.a2b_qp(b"=") == b""
assert binascii.a2b_qp(b"= ") == b"= "
assert binascii.a2b_qp(b"==") == b"="
assert binascii.a2b_qp(b"=\rAB") == b""
assert binascii.a2b_qp(b"=\rAB\nCD") == b"CD"
assert binascii.b2a_qp(b"_", header=True) == b"=5F"
assert binascii.b2a_qp(b"x y", header=True) == b"x_y"
assert binascii.b2a_qp(b"x y", header=True, quotetabs=True) == b"x=20y"
assert binascii.b2a_qp(b"x \ry\t\r") == b"x \ry\t\r"
assert binascii.b2a_qp(b".") == b"=2E"
assert binascii.b2a_qp(b".\n") == b"=2E\n"
assert binascii.b2a_qp(b".\r") == b"=2E\r"
assert binascii.b2a_qp(b".\0") == b"=2E=00"
assert binascii.b2a_qp(b"a.\n") == b"a.\n"
assert binascii.b2a_qp(b"\xff\r\n\xff\n\xff") == b"=FF\r\n=FF\r\n=FF"
assert binascii.b2a_qp(b"0" * 75 + b"\xff\r\n\xff\r\n\xff") == (
    b"0" * 75 + b"=\r\n=FF\r\n=FF\r\n=FF"
)

print("OK")
