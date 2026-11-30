import codecs
import _codecs


# 1. Exception notes added by codecs.encode / codecs.decode
def bad_enc(s, errors="strict"):
    raise RuntimeError("boom-enc")


def bad_dec(b, errors="strict"):
    raise RuntimeError("boom-dec")


def search_bad(name):
    if name == "ap_bad_note_test":
        return codecs.CodecInfo(bad_enc, bad_dec, name="ap_bad_note_test")
    return None


codecs.register(search_bad)
try:
    try:
        codecs.encode("x", "ap_bad_note_test")
    except RuntimeError as exc:
        assert exc.__notes__ == ["encoding with 'ap_bad_note_test' codec failed"], exc.__notes__
    else:
        raise AssertionError("RuntimeError not raised")

    try:
        codecs.decode(b"x", "ap_bad_note_test")
    except RuntimeError as exc:
        assert exc.__notes__ == ["decoding with 'ap_bad_note_test' codec failed"], exc.__notes__
    else:
        raise AssertionError("RuntimeError not raised")
finally:
    codecs.unregister(search_bad)


# 2. Text-encoding denylist on str.encode / bytes.decode
try:
    "abc".encode("hex")
except LookupError:
    pass
else:
    raise AssertionError("'abc'.encode('hex') did not raise LookupError")

try:
    b"abc".decode("rot-13")
except LookupError:
    pass
else:
    raise AssertionError("b'abc'.decode('rot-13') did not raise LookupError")


# 3. replace_errors emits one '?' per char in UnicodeEncodeError span
assert "\ud800\ud801".encode("utf-8", "replace") == b"??"


# 4. UTF-16 / UTF-32 lone surrogate rejection + error handlers
for enc in ("utf-16", "utf-16-le", "utf-16-be", "utf-32", "utf-32-le", "utf-32-be"):
    try:
        "\ud800".encode(enc)
    except UnicodeEncodeError:
        pass
    else:
        raise AssertionError(f"lone surrogate encode({enc!r}) did not raise")
    assert "\ud800".encode(enc, "ignore") == "".encode(enc)


# 5. UTF-16 incremental partial high surrogate held back when final=False
for enc in ("utf-16-le", "utf-16-be"):
    dec = codecs.getincrementaldecoder(enc)()
    raw = "\U00010000".encode(enc)
    assert dec.decode(raw[:2], False) == ""
    assert dec.decode(raw[2:], True) == "\U00010000"


# 6. UTF-8 incremental decoder rejects invalid lead/overlong prefixes immediately
for bad in (b"\xc0", b"\xc1", b"\xf5", b"\xff", b"\xe0\x80", b"\xf0\x80", b"\xf4\x90"):
    dec = codecs.getincrementaldecoder("utf-8")()
    try:
        dec.decode(bad, False)
    except UnicodeDecodeError:
        pass
    else:
        raise AssertionError(f"incremental utf-8 did not reject {bad!r}")


# 7. Error handler returning position <= i (e.g. 0) and bad handler return type
seen = []


def rewind_handler(exc):
    seen.append(exc.start)
    if len(seen) == 1:
        return ("!", 0)
    return ("?", exc.end)


codecs.register_error("test_rewind", rewind_handler)
assert b"\x80".decode("ascii", "test_rewind") == "!?"
assert seen == [0, 0]

codecs.register_error("test_bad_ret", lambda exc: (1, 2, 3))
try:
    b"\x80".decode("ascii", "test_bad_ret")
except TypeError:
    pass
else:
    raise AssertionError("bad error handler return did not raise TypeError")


# 8. charmap int2int / int2bytes mapping & bad decode args
assert _codecs.charmap_decode(b"\x00", "strict", {0: 0x41}) == ("A", 1)
assert _codecs.charmap_encode("A", "strict", {0x41: b"xy"}) == (b"xy", 1)
try:
    _codecs.ascii_decode(5)
except TypeError:
    pass
else:
    raise AssertionError("ascii_decode(5) did not raise TypeError")

print("OK")
