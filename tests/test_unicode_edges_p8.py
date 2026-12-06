"""Regression tests for str, format, %-formatting, and string literal conformance fixes."""

import sys


def test_find_rfind_clamped():
    assert "ab".find("xxx", sys.maxsize + 1, 0) == -1
    assert "ab".rfind("xxx", sys.maxsize + 1, 0) == -1
    assert "ab".find("a", -(sys.maxsize + 5), sys.maxsize + 5) == 0
    assert "ab".rfind("b", -(sys.maxsize + 5), sys.maxsize + 5) == 1


def test_find_arity_messages():
    for name in ("find", "rfind", "index", "rindex", "count", "startswith", "endswith"):
        try:
            getattr("hello", name)("x", None, None, None)
            assert False, f"expected TypeError for {name}"
        except TypeError as exc:
            assert str(exc).startswith(f"{name}("), f"{name}: {exc}"


def test_format_zero_pad_str():
    assert "{[[]}".format({"[": "a"}) == "a"
    assert "{[{}]}".format({"{}": "a"}) == "a"
    assert "0x{:0{:d}X}".format(0x0, 16) == "0x0000000000000000"
    for bad in ("{a{}b}", "{a{b}", "{[}"):
        try:
            bad.format(42)
            assert False, f"expected ValueError for {bad!r}"
        except ValueError:
            pass
    assert "{0:0s}".format("result") == "result"
    assert "{0:05s}".format("x") == "x0000"
    assert "{0:>05s}".format("x") == "0000x"
    for bad in ("=5s", "0=5s"):
        try:
            format("x", bad)
            assert False, f"expected ValueError for {bad!r}"
        except ValueError:
            pass
    try:
        "{0.}".format(0)
        assert False, "expected ValueError for empty attr"
    except ValueError:
        pass
    try:
        "{0]}".format()
        assert False, "expected KeyError for unmatched ]"
    except KeyError:
        pass
    try:
        "{0[0]x}".format([None])
        assert False, "expected ValueError for trailing char after ]"
    except ValueError:
        pass
    try:
        "{: }".format("")
        assert False, "expected ValueError for space sign on str"
    except ValueError as exc:
        assert "Space not allowed in string format specifier" in str(exc), str(exc)
    try:
        "{0:{1:{2}}}".format("abc", "s", "")
        assert False, "expected ValueError for max format recursion"
    except ValueError:
        pass


def test_percent_length_modifiers():
    assert "%3ld" % 42 == " 42"
    assert "%hd" % 42 == "42"
    assert "%Lf" % 1.5 == "1.500000"
    class Idx:
        def __index__(self):
            return 109

    assert "%c" % Idx() == "m"
    assert "%ld" % -7 == "-7"
    for fmt, args in (("%*s", (sys.maxsize + 1, "")), ("%.*f", (sys.maxsize + 1, 1.0))):
        try:
            fmt % args
            assert False, f"expected OverflowError for {fmt!r}"
        except OverflowError:
            pass


def test_format_auto_numbering_and_huge_item():
    assert "{f}{}".format(4, f="test") == "test4"
    assert "{}{f}".format(4, f="test") == "4test"
    assert "a{:{}}b".format("x", "^10") == "a    x     b"
    for bad in ("{}{1}", "{1}{}", "{:{1}}", "{0:{}}"):
        try:
            bad.format(1, 2)
            assert False, f"expected ValueError for {bad!r}"
        except ValueError:
            pass
    huge_fmt = "{{{}:.6f}}".format(sys.maxsize + 1)
    try:
        huge_fmt.format(2.34)
        assert False, "expected ValueError for huge item number"
    except ValueError:
        pass
    huge_idx = "{{[{}]}}".format(sys.maxsize + 1)
    try:
        huge_idx.format([0])
        assert False, "expected ValueError for huge index"
    except ValueError:
        pass


def test_percent_int_vs_index():
    class PseudoFloat:
        def __init__(self, v):
            self.v = v

        def __int__(self):
            return int(self.v)

    assert "%d" % PseudoFloat(3.9) == "3"
    assert "%i" % PseudoFloat(3.9) == "3"
    assert "%u" % PseudoFloat(3.9) == "3"

    class RaisingNumber:
        def __int__(self):
            raise RuntimeError("int")

        def __index__(self):
            raise RuntimeError("index")

    rn = RaisingNumber()
    for spec in ("%d", "%i", "%u"):
        try:
            spec % rn
            assert False, f"expected RuntimeError('int') for {spec}"
        except RuntimeError as exc:
            assert str(exc) == "int", (spec, str(exc))
    for spec in ("%x", "%X", "%o"):
        try:
            spec % rn
            assert False, f"expected RuntimeError('index') for {spec}"
        except RuntimeError as exc:
            assert str(exc) == "index", (spec, str(exc))


def test_unicode_literal_overflow():
    try:
        eval("'\\Ufffffffe'")
        assert False, "expected SyntaxError"
    except SyntaxError:
        pass
    try:
        eval("'\\U00110000'")
        assert False, "expected SyntaxError"
    except SyntaxError:
        pass


def test_removeprefix_removesuffix_subclass():
    class Sub(str):
        pass

    s = Sub("spam")
    r1 = s.removeprefix("python")
    assert type(r1) is str and r1 == "spam" and r1 is not s
    r2 = s.removesuffix("python")
    assert type(r2) is str and r2 == "spam" and r2 is not s
    r3 = s.removesuffix("")
    assert type(r3) is str and r3 == "spam" and r3 is not s


def test_repeat_id_preserving():
    a = "abc" * 10
    assert (a * 1) is a
    assert (1 * a) is a

    class Sub(str):
        pass

    s = Sub("abc")
    r = s * 1
    assert type(r) is str and r is not s


if __name__ == "__main__":
    test_find_rfind_clamped()
    test_find_arity_messages()
    test_format_zero_pad_str()
    test_percent_length_modifiers()
    test_format_auto_numbering_and_huge_item()
    test_percent_int_vs_index()
    test_unicode_literal_overflow()
    test_removeprefix_removesuffix_subclass()
    test_repeat_id_preserving()
    print("OK")
