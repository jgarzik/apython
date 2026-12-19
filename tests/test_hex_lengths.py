# Hexadecimal digits of every length either side of the 16 bytes that are
# converted at once, from every object that gives them.
import binascii
import hashlib

data = bytes((i * 37 + 11) & 255 for i in range(300))


def expected(piece):
    return "".join("%02x" % byte for byte in piece)


wrong = 0
for length in [*range(70), 127, 128, 129, 255, 256, 257, 300]:
    for start in (0, 1, 7):
        piece = data[start:start + length]
        digits = expected(piece)
        for answer in (piece.hex(), bytearray(piece).hex(),
                       memoryview(piece).hex(),
                       binascii.hexlify(piece).decode(),
                       binascii.b2a_hex(bytearray(piece)).decode(),
                       piece.hex(":").replace(":", ""),
                       binascii.hexlify(piece, "-", 3).decode().replace("-", "")):
            wrong += answer != digits or len(answer) != 2 * len(piece)
        wrong += bytes.fromhex(digits) != piece
print("wrong:", wrong)
print(bytes(range(256)).hex())
print(b"\xff\x00\x9a\xf0".hex(), b"".hex() == "", b"z".hex())
digits = data[:40].hex()
print(hash(digits) == hash(expected(data[:40])), {expected(data[:40]): 1}[digits],
      digits.isascii(), digits[5:9], digits.upper())
print(hashlib.sha256(b"").hexdigest())
print(hashlib.shake_128(b"").hexdigest(50))
