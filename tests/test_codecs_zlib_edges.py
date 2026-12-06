"""Regression tests for codecs, codec error callbacks, Unicode*Error args, and zlib."""

import codecs
import io
import warnings
import zlib


def test_codec_name_normalization():
    found = (1, 2, 3, 4)
    not_found = (None, None, None, None)

    def search(name):
        return found if name == "aaa_8" else not_found

    codecs.register(search)
    try:
        assert codecs.lookup("aaa_8") == found
        assert codecs.lookup("AAA-8") == found
        assert codecs.lookup("AAA---8") == found
        assert codecs.lookup("AAA   8") == found
        assert codecs.lookup("aaa\xe9\u20ac-8") == found
        assert codecs.lookup("AAA.8") == not_found
        assert codecs.lookup("AAA...8") == not_found
    finally:
        codecs.unregister(search)


def test_escape_encode_decode():
    assert codecs.escape_encode(b"a'b") == (b"a\\'b", 3)
    for bad in ("spam", bytearray(b"spam")):
        try:
            codecs.escape_encode(bad)
            assert False, f"expected TypeError for {type(bad)}"
        except TypeError:
            pass

    assert codecs.escape_decode(b"[\\\n]") == (b"[]", 4)
    assert codecs.escape_decode(br"[\78]") == (b"[\x078]", 5)
    assert codecs.escape_decode(br"[\x41]") == (b"[A]", 6)
    for bad in (br"\x", br"[\x]", br"\x0", br"[\x0]", b"\\"):
        try:
            codecs.escape_decode(bad)
            assert False, f"expected ValueError for {bad!r}"
        except ValueError:
            pass
    assert codecs.escape_decode(br"[\x]\x", "ignore") == (b"[]", 6)
    assert codecs.escape_decode(br"[\x]\x", "replace") == (b"[?]?", 6)
    assert codecs.escape_decode(br"[\x0]\x0", "ignore") == (b"[]", 8)
    assert codecs.escape_decode(br"[\x0]\x0", "replace") == (b"[?]?", 8)

    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always")
        assert codecs.escape_decode(br"\8") == (b"\\8", 2)
        assert any(issubclass(x.category, DeprecationWarning) for x in w)


def test_unicode_and_raw_escape_decode():
    assert codecs.unicode_escape_decode(r"\u1234") == ("\u1234", 6)
    assert codecs.raw_unicode_escape_decode(r"\u1234") == ("\u1234", 6)
    assert codecs.unicode_escape_decode(r"\U00110000", "replace") == ("\ufffd", 10)
    assert codecs.raw_unicode_escape_decode(r"\U00110000", "replace") == ("\ufffd", 10)
    assert codecs.unicode_escape_decode(b"[\\x0]\\x0", "ignore") == ("[]", 8)
    assert codecs.raw_unicode_escape_decode(b"[\\u00]\\u00", "ignore") == ("[]", 10)
    assert codecs.unicode_escape_decode(b"\\", "strict", False) == ("", 0)
    assert codecs.raw_unicode_escape_decode(b"\\", "strict", False) == ("", 0)
    assert codecs.raw_unicode_escape_decode(b"\\\\", "strict", False) == ("\\\\", 2)
    assert codecs.raw_unicode_escape_decode(b"\\\\\\", "strict", False) == ("\\\\", 2)

    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always")
        assert codecs.unicode_escape_decode(b"\\z") == ("\\z", 2)
        assert any(issubclass(x.category, DeprecationWarning) for x in w)

    # StreamReader over unicode-escape with \r\n across chunk boundaries
    lines = ["    " + ("x" * 70) + "\r\n"] * 5
    stream = io.BytesIO("".join(lines).encode("unicode-escape"))
    reader = codecs.getreader("unicode-escape")(stream)
    assert list(reader) == lines


def test_utf_errors_and_callbacks():
    # UTF-16BE/LE lone high surrogate + 1 trailing byte -> single U+FFFD
    assert b"\x00\xd8A".decode("utf-16le", "replace") == "\ufffd"
    assert b"\xd8\x00\xdc".decode("utf-16be", "replace") == "\ufffd"

    # UTF-8 surrogateescape error span excludes already-escaped DC80..DCFF
    try:
        "[\uDC80\uD800\uDFFF]".encode("utf-8", "surrogateescape")
        assert False
    except UnicodeEncodeError as exc:
        assert exc.object[exc.start:exc.end] == "\uD800\uDFFF"

    # ascii_decode reports one byte at a time to custom handlers
    def handler1(exc):
        l = ["<%d>" % exc.object[p] for p in range(exc.start, exc.end)]
        return ("[%s]" % "".join(l), exc.end)

    codecs.register_error("test.edges_h1", handler1)
    assert b"\x00\x81\x7f\x80\xff".decode("ascii", "test.edges_h1") == "\x00[<129>]\x7f[<128>][<255>]"
    assert b"\\u3042\\u3xxx".decode("unicode-escape", "test.edges_h1") == "\u3042[<92><117><51>]xxx"

    # Non-ASCII str replacement and odd-length bytes replacement rejected for UTF encoders
    repl_holder = [None]

    def repl_handler(exc):
        return (repl_holder[0], exc.end)

    codecs.register_error("test.edges_repl", repl_handler)
    repl_holder[0] = "\U0001f40d"
    for enc in ("utf-8", "utf-16", "utf-32"):
        try:
            "[\udc80]".encode(enc, "test.edges_repl")
            assert False, f"expected UnicodeEncodeError for {enc}"
        except UnicodeEncodeError as exc:
            assert (exc.start, exc.end) == (1, 2)

    repl_holder[0] = b"abc"
    for enc in ("utf-16le", "utf-16be", "utf-32le", "utf-32be"):
        try:
            "[\udc80]".encode(enc, "test.edges_repl")
            assert False, f"expected UnicodeEncodeError for {enc}"
        except UnicodeEncodeError as exc:
            assert (exc.start, exc.end) == (1, 2)

    # UnicodeEncodeError / UnicodeDecodeError / UnicodeTranslateError arg validation
    for cls, good in (
        (UnicodeEncodeError, ("ascii", "x", 0, 1, "bad")),
        (UnicodeDecodeError, ("ascii", b"x", 0, 1, "bad")),
        (UnicodeTranslateError, ("x", 0, 1, "bad")),
    ):
        try:
            cls(*good[:-1])
            assert False, f"expected TypeError for short args on {cls}"
        except TypeError:
            pass
        try:
            cls(*(good + ("extra",)))
            assert False, f"expected TypeError for extra args on {cls}"
        except TypeError:
            pass
        try:
            cls(42, *good[1:])
            assert False, f"expected TypeError for bad arg0 on {cls}"
        except TypeError:
            pass


def test_zlib_edges():
    class CustomInt:
        def __index__(self):
            return 10

    raw = b"hello world " * 50
    mv = memoryview(raw)
    comp = zlib.compress(mv)
    assert zlib.decompress(memoryview(comp)) == raw
    assert codecs.encode(mv, "zlib_codec") == comp

    co = zlib.compressobj()
    try:
        co.compress(data=raw)
        assert False
    except TypeError:
        pass

    do = zlib.decompressobj()
    try:
        do.decompress(data=comp)
        assert False
    except TypeError:
        pass

    assert do.decompress(comp, CustomInt()) == raw[:10]
    assert do.flush(CustomInt()) == raw[10:]


if __name__ == "__main__":
    test_codec_name_normalization()
    test_escape_encode_decode()
    test_unicode_and_raw_escape_decode()
    test_utf_errors_and_callbacks()
    test_zlib_edges()
    print("OK")
