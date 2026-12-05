"""Differential tests for cmath special values, Smith division, and __complex__."""

import cmath
import math


def test_cmath_user_object():
    class BadComplex:
        def __init__(self, v):
            self.v = v

        def __complex__(self):
            return self.v

    for bad in (1, 2.5, "3j", None):
        try:
            cmath.acos(BadComplex(bad))
            assert False, bad
        except TypeError:
            pass
    print("user_object ok")


def test_cmath_log_sign():
    z = cmath.log(1.0, 0.5)
    assert z.real == 0.0 and math.copysign(1.0, z.real) == -1.0
    assert z.imag == 0.0 and math.copysign(1.0, z.imag) == -1.0
    print("log_sign ok")


def test_cmath_special_values():
    z = cmath.acosh(complex(0.0, float("nan")))
    assert math.isnan(z.real) and math.isnan(z.imag)
    z = cmath.tanh(complex(0.0, float("nan")))
    assert math.isnan(z.real) and math.isnan(z.imag)
    z = cmath.tan(complex(float("nan"), 0.0))
    assert math.isnan(z.real) and math.isnan(z.imag)
    z = cmath.rect(float("inf"), 0.0)
    assert math.isinf(z.real) and z.real > 0 and z.imag == 0.0
    z = cmath.rect(0.0, float("inf"))
    assert z == 0j
    for fn, arg in [
        (cmath.exp, complex(0.0, float("inf"))),
        (cmath.tanh, complex(0.0, float("inf"))),
        (cmath.tan, complex(float("inf"), 0.0)),
        (cmath.sin, complex(float("inf"), 0.0)),
        (cmath.cos, complex(float("inf"), 0.0)),
    ]:
        try:
            fn(arg)
            assert False, (fn, arg)
        except ValueError:
            pass
    try:
        cmath.rect(float("inf"), float("inf"))
        assert False
    except ValueError:
        pass
    try:
        cmath.polar(complex(1.4e308, 1.4e308))
        assert False
    except OverflowError:
        pass
    print("special_values ok")


test_cmath_user_object()
test_cmath_log_sign()
test_cmath_special_values()
