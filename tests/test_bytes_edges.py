for cls in (bytes, bytearray):
    b = cls(b"abcabc")

    # 1. None for start/end in find/rfind/index/rindex/count/startswith/endswith
    assert b.find(b"bc", None) == 1
    assert b.find(b"bc", None, None) == 1
    assert b.find(b"bc", 2, None) == 4
    assert b.find(b"bc", None, 4) == 1
    assert b.rfind(b"bc", None, None) == 4
    assert b.index(b"bc", None, None) == 1
    assert b.rindex(b"bc", None, None) == 4
    assert b.count(b"bc", None, None) == 2
    assert b.count(b"bc", 2, None) == 1
    assert b.count(b"bc", None, 4) == 1
    assert b.startswith(b"ab", None, None) is True
    assert b.startswith(b"bc", 1, None) is True
    assert b.endswith(b"bc", None, None) is True
    assert b.endswith(b"ab", None, 2) is True

    # 2. Empty needle with start > len returns -1
    assert cls(b"abc").find(b"", 4) == -1
    assert cls(b"abc").rfind(b"", 4) == -1
    assert cls(b"abc").find(b"", 3) == 3
    assert cls(b"abc").rfind(b"", 3) == 3

    # 3. split / rsplit keyword args sep= and maxsplit=
    assert cls(b"a|b|c|d").split(sep=b"|", maxsplit=1) == [b"a", b"b|c|d"]
    assert cls(b"a|b|c|d").rsplit(sep=b"|", maxsplit=1) == [b"a|b|c", b"d"]
    assert cls(b"a b c").split(maxsplit=1) == [b"a", b"b c"]
    assert cls(b"a b c").rsplit(maxsplit=1) == [b"a b", b"c"]
    assert cls(b"a b c").split(sep=None, maxsplit=1) == [b"a", b"b c"]

    # 4. split / rsplit ASCII whitespace includes \x0b and \x0c, excludes \x1c..\x1f
    assert cls(b"a\x0bb\x0cc").split() == [b"a", b"b", b"c"]
    assert cls(b"a\x0bb\x0cc").rsplit() == [b"a", b"b", b"c"]
    assert cls(b"\x0b\x0c\x1c\x1d\x1e\x1f").split() == [b"\x1c\x1d\x1e\x1f"]
    assert cls(b"\x0b\x0c\x1c\x1d\x1e\x1f").rsplit() == [b"\x1c\x1d\x1e\x1f"]

    # 5. fromhex skips \v and \f
    assert cls.fromhex(" 1A\n2B\t30\v\f") == cls(b"\x1a\x2b\x30")

# 6. bytes.__contains__ accepts bytearray/memoryview; bytes * 1 preserves identity
assert bytearray(b"bc") in b"abc"
assert memoryview(b"bc") in b"abc"
x = b"hello"
assert (x * 1) is x

print("OK")
