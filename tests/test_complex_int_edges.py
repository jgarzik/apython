"""Regression tests for complex and int conformance edge cases."""

import math
import operator


def test_complex_divmod_zero():
    for a, b in ((1j, 0.0), (0.0, 0j), (1+0j, 0.0), (1.0, 0j), (0j, 0j)):
        try:
            divmod(a, b)
            assert False, f"expected TypeError for divmod({a!r}, {b!r})"
        except TypeError:
            pass


def test_complex_dunder_complex_subclass():
    class Sub(complex):
        pass

    class Sub2(complex):
        def __complex__(self):
            return 42j

    z = Sub(1, 2)
    c = z.__complex__()
    assert type(c) is complex
    assert c == 1 + 2j
    assert complex(Sub2(1j)) == 42j


def test_complex_int_overflow():
    huge = 10 ** 1000

    class WithIndex:
        def __init__(self, v):
            self.v = v

        def __index__(self):
            return self.v

    for fn in (
        lambda: 1j + huge,
        lambda: 1j - huge,
        lambda: 1j * huge,
        lambda: complex(huge),
        lambda: complex(-huge),
        lambda: complex(huge, 1),
        lambda: complex(1, huge),
        lambda: complex(WithIndex(1 << 2000)),
    ):
        try:
            fn()
            assert False, "expected OverflowError"
        except OverflowError:
            pass


def test_complex_nan_string():
    assert math.isnan(complex("-nan").real)
    assert math.isnan(complex("-nanj").imag)
    assert math.isnan(complex("-nan-nanj").real)
    assert math.isnan(complex("-nan-nanj").imag)
    assert math.isnan(complex("nan").real)


def test_complex_richcompare_boundaries():
    for i in range(1, 10):
        base = 2 ** (52 + i)
        mult = 2 ** i
        for delta in range(1, 30):
            n = base + delta
            z = complex(n, 0.0)
            assert (z == n) is (delta % mult == 0)
            assert (z != n) is (delta % mult != 0)
            z2 = complex(n, float(i))
            assert (z2 == n) is False
            assert (z2 != n) is True
    assert (complex(1, 0) == (1 << 2000)) is False


def test_complex_format():
    assert format(1.123 - 3.123j, "^20.2") == "     (1.1-3.1j)     "
    assert format(complex(0.0, -3.123), ".2") == "-3.1j"
    assert format(3.123j, ".2") == "3.1j"
    assert format(complex(-0.0, -3.123), ".2") == "(-0-3.1j)"
    assert format(1.5e21 + 3000j, ",.2f") == "1,500,000,000,000,000,000,000.00+3,000.00j"
    assert format(1 + 1j, "#.0e") == "1.e+00+1.e+00j"
    assert format(1 + 1j, "#.0f") == "1.+1.j"
    assert format(1.1 + 1.1j, "#g") == "1.10000+1.10000j"
    z = complex(4 / 7, -100 / 7)
    assert format(z, "-") == str(z)
    assert format(1 + 2j, "#") == "(1.+2.j)"


def test_int_bytes_and_format():
    class SubStr(str):
        pass

    assert (0).to_bytes(1, SubStr("big")) == b"\x00"
    assert int.from_bytes(b"\x01", SubStr("little")) == 1
    try:
        int.from_bytes([0], "big\x00")
        assert False
    except ValueError:
        pass
    try:
        (0).to_bytes(1, "little\x00")
        assert False
    except ValueError:
        pass
    try:
        int.from_bytes(0, "big")
        assert False
    except TypeError:
        pass
    try:
        format(3, ",s")
        assert False
    except ValueError as exc:
        assert "Cannot specify ',' with 's'" in str(exc), str(exc)


if __name__ == "__main__":
    test_complex_divmod_zero()
    test_complex_dunder_complex_subclass()
    test_complex_int_overflow()
    test_complex_nan_string()
    test_complex_richcompare_boundaries()
    test_complex_format()
    test_int_bytes_and_format()
    print("OK")
