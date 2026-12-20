"""struct: numbers out of range, offsets, and a buffer whose owner tries to resize it."""
import struct


def t(n, f, *a):
    try:
        print(n, repr(f(*a))[:150])
    except Exception as e:
        print(n, type(e).__name__, str(e)[:200])


class I:
    def __index__(s):
        return 1


S = struct
for fmt, v in (("P", -1), ("P", 2**70), ("P", -2**70), ("P", -2**63), ("P", -2**63-1), ("P", 2**64-1), ("P", "a"), ("P", 1.5), ("P", I()), ("e", 2**2000), ("e", 70000), ("e", "a"), ("f", 2**2000), ("f", 1e40), ("d", 2**2000), ("d", "a"), ("b", 200), ("b", "a"), ("?", []), ("c", "a"), ("c", b"ab"), ("s", "a"), ("p", "a"), ("<b", 200), ("<i", 2**40), ("<q", 2**70), (">Q", -1), ("<e", 2**2000), ("<d", 2**2000), ("<f", 2**2000), ("<f", 1e40), ("q", 2**70), ("Q", -1), ("N", -1), ("n", 2**70), ("i", 1.5), ("<i", 1.5), ("H", None), ("<P", 1), ("3z", 1), ("", 1), ("2i", 1)):
    t("pack " + fmt, S.pack, fmt, v)
    t("pi " + fmt, S.pack_into, fmt, bytearray(16), 0, v)
for o in (-1, -4, -5, 0, 5, 6, 2**70, -2**70, "a", None, I(), 2**62):
    for f in ("4s", "0s", "i", "8s"):
        t("uf %s %s" % (f, o if not isinstance(o, I) else 1), S.unpack_from, f, b"123456", o)
        t("pi %s %s" % (f, o if not isinstance(o, I) else 1), S.pack_into, f, bytearray(6), o, b"1234" if "s" in f else 1)
ba = bytearray(b"12345678")


class C:
    def __index__(s):
        ba.clear()
        return 0


t("clr", S.unpack_from, "i", ba, C()); t("clr", S.pack_into, "i", ba, C(), 5); t("clr", S.pack_into, "i", ba, 0, C()); print(ba)
t("un", S.unpack, "i", b"123"); t("un", S.unpack, "i", "abcd"); t("it", S.iter_unpack, "i", b"123"); t("it", S.iter_unpack, "", b""); t("it", lambda: list(S.iter_unpack("2s", b"1234"))); t("cs", S.calcsize, "999999999999999999999i"); t("cs", S.calcsize, "9223372036854775807i"); t("cs", S.calcsize, 5); t("cs", S.calcsize, "\xe9"); t("cs", S.calcsize, "i\0i"); t("cs", S.calcsize, "5"); t("pi", S.pack_into, "i", b"1234", 0, 1); t("pi", S.pack_into, "i"); t("pi", S.pack_into, "i", bytearray(4)); t("pi", S.pack_into); t("p", S.pack); t("uf", S.unpack_from, "i", "a"); t("uf", S.unpack_from)
t("S", S.Struct, 5); t("S", S.Struct); t("S", S.Struct("i").unpack, b""); t("S", S.Struct("i").pack); t("S", S.Struct("i").pack, 1, 2); t("S", lambda: S.Struct("i").size)

# What an error leaves behind.
b = bytearray(b"x" * 16)
for f, a in (("hhh", (1, "a", 2)), ("4sh", (b"ab", "a")), ("bih", (1, 2, 2**40)), ("2xhh", (1, None)), ("5pb", (b"a", None)), (">dd", (1.0, "a"))):
    b[:] = b"x" * 16; t("pi", struct.pack_into, f, b, 1, *a); print(bytes(b))
