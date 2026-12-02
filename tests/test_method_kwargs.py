"""Differential tests for Python 3.12 keyword-accepting builtin methods."""


def check(label, fn):
    try:
        r = fn()
        print(label, "OK", repr(r))
    except Exception as e:
        print(label, type(e).__name__)


# 1. bytes.decode / bytearray.decode(encoding='utf-8', errors='strict')
for cls in (bytes, bytearray):
    name = cls.__name__
    check(f"{name}.decode kw errors", lambda c=cls: c(b"a\xffb").decode(errors="ignore"))
    check(f"{name}.decode kw both", lambda c=cls: c(b"a\xffb").decode(encoding="utf-8", errors="replace"))
    check(f"{name}.decode pos+kw", lambda c=cls: c(b"a\xffb").decode("utf-8", errors="replace"))
    check(f"{name}.decode dup enc", lambda c=cls: c(b"a").decode("utf-8", encoding="ascii"))
    check(f"{name}.decode bogus", lambda c=cls: c(b"a").decode(bogus="ignore"))
    check(f"{name}.decode too many", lambda c=cls: c(b"a").decode("utf-8", "strict", "extra"))

# 2. str.encode(encoding='utf-8', errors='strict')
check("str.encode kw errors", lambda: "a\ud800b".encode(errors="ignore"))
check("str.encode kw both", lambda: "a\u00e9".encode(encoding="ascii", errors="replace"))
check("str.encode pos+kw", lambda: "a\u00e9".encode("ascii", errors="ignore"))
check("str.encode dup enc", lambda: "a".encode("utf-8", encoding="ascii"))
check("str.encode bogus", lambda: "a".encode(bogus="ignore"))
check("str.encode too many", lambda: "a".encode("utf-8", "strict", "extra"))

# 3. str/bytes/bytearray.splitlines(keepends=False)
check("str.splitlines kw true", lambda: "a\nb\r\nc".splitlines(keepends=True))
check("str.splitlines kw int", lambda: "a\nb".splitlines(keepends=1))
check("str.splitlines kw false", lambda: "a\nb".splitlines(keepends=False))
check("str.splitlines dup", lambda: "a\nb".splitlines(True, keepends=False))
check("str.splitlines bogus", lambda: "a\nb".splitlines(bogus=True))
check("str.splitlines too many", lambda: "a\nb".splitlines(True, 1))

for cls in (bytes, bytearray):
    name = cls.__name__
    check(f"{name}.splitlines kw true", lambda c=cls: c(b"a\nb\r\nc").splitlines(keepends=True))
    check(f"{name}.splitlines kw false", lambda c=cls: c(b"a\nb").splitlines(keepends=False))
    check(f"{name}.splitlines dup", lambda c=cls: c(b"a\nb").splitlines(True, keepends=False))
    check(f"{name}.splitlines bogus", lambda c=cls: c(b"a\nb").splitlines(bogus=True))
    check(f"{name}.splitlines too many", lambda c=cls: c(b"a\nb").splitlines(True, 1))

# 4. str/bytes/bytearray.expandtabs(tabsize=8)
check("str.expandtabs kw", lambda: "a\tb".expandtabs(tabsize=4))
check("str.expandtabs dup", lambda: "a\tb".expandtabs(4, tabsize=4))
check("str.expandtabs bogus", lambda: "a\tb".expandtabs(bogus=4))
check("str.expandtabs too many", lambda: "a\tb".expandtabs(4, 8))

for cls in (bytes, bytearray):
    name = cls.__name__
    check(f"{name}.expandtabs kw", lambda c=cls: c(b"a\tb").expandtabs(tabsize=4))
    check(f"{name}.expandtabs dup", lambda c=cls: c(b"a\tb").expandtabs(4, tabsize=4))
    check(f"{name}.expandtabs bogus", lambda c=cls: c(b"a\tb").expandtabs(bogus=4))
    check(f"{name}.expandtabs too many", lambda c=cls: c(b"a\tb").expandtabs(4, 8))

# 5. bytes/bytearray.translate(table, /, delete=b'')
for cls in (bytes, bytearray):
    name = cls.__name__
    check(f"{name}.translate kw delete", lambda c=cls: c(b"abcd").translate(None, delete=b"bd"))
    check(f"{name}.translate pos-only table", lambda c=cls: c(b"abcd").translate(table=None))
    check(f"{name}.translate dup delete", lambda c=cls: c(b"abcd").translate(None, b"b", delete=b"c"))
    check(f"{name}.translate bogus", lambda c=cls: c(b"abcd").translate(None, bogus=b"b"))
    check(f"{name}.translate too many", lambda c=cls: c(b"abcd").translate(None, b"b", b"c"))

# 6. str/bytes/bytearray.split/rsplit upper positional arity check
check("str.split too many", lambda: "a b c".split(" ", 1, 2))
check("str.rsplit kw", lambda: "a b c".rsplit(sep=" ", maxsplit=1))
check("str.rsplit too many", lambda: "a b c".rsplit(" ", 1, 2))
check("bytes.split too many", lambda: b"a b c".split(b" ", 1, 2))
check("bytes.rsplit kw", lambda: b"a b c".rsplit(sep=b" ", maxsplit=1))
check("bytearray.rsplit kw", lambda: bytearray(b"a b c").rsplit(sep=b" ", maxsplit=1))

# 7. memoryview.tobytes(order='C') and memoryview.cast(format, shape=...)
mv = memoryview(b"\x01\x00\x02\x00")
check("mv.tobytes kw C", lambda: mv.tobytes(order="C"))
check("mv.tobytes kw None", lambda: mv.tobytes(order=None))
check("mv.tobytes bad order", lambda: mv.tobytes(order="Z"))
check("mv.tobytes dup", lambda: mv.tobytes("C", order="C"))
check("mv.tobytes bogus", lambda: mv.tobytes(bogus="C"))
check("mv.tobytes too many", lambda: mv.tobytes("C", "F"))
check("mv.cast kw format", lambda: list(mv.cast(format="H")))
check("mv.cast dup format", lambda: mv.cast("H", format="B"))
check("mv.cast bogus", lambda: mv.cast("B", bogus=1))
check("mv.cast too many", lambda: mv.cast("B", [4], 99))
