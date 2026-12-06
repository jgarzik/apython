import math


class Idx:
    def __init__(self, v):
        self.v = v

    def __index__(self):
        return self.v


# __index__ acceptance across integer-taking math functions
assert math.gcd(Idx(12), Idx(18)) == 6
assert math.lcm(Idx(12), Idx(18)) == 36
assert math.isqrt(Idx(100)) == 10
assert math.perm(Idx(5), Idx(2)) == 20
assert math.comb(Idx(5), Idx(2)) == 10
class SubInt(int):
    pass


assert math.ldexp(1.5, SubInt(3)) == 12.0
assert math.ldexp(1.5, True) == 3.0
try:
    math.ldexp(1.5, Idx(3))
    assert False
except TypeError:
    pass
assert math.nextafter(1.0, 2.0, steps=Idx(0)) == 1.0
assert math.nextafter(1.0, 2.0, steps=Idx(2)) == math.nextafter(
    math.nextafter(1.0, 2.0), 2.0
)

# math.comb symmetry & bounds for huge n
big = 1 << 100
assert math.comb(big, big) == 1
assert math.comb(big, big - 1) == big
assert math.comb(big, big + 1) == 0
assert math.comb(5, 10) == 0

# math.pow pole at 0.0 ** (finite negative)
for x in (0.0, -0.0):
    for y in (-1.0, -2.0, -0.5):
        try:
            math.pow(x, y)
            assert False, f"expected ValueError for pow({x}, {y})"
        except ValueError:
            pass
assert math.pow(0.0, float("-inf")) == float("inf")
assert math.pow(-0.0, float("-inf")) == float("inf")

# math.nextafter steps= keyword and zero crossing
assert math.nextafter(0.0, 1.0, steps=0) == 0.0
assert math.copysign(1.0, math.nextafter(-0.0, 1.0, steps=0)) == -1.0
assert math.copysign(1.0, math.nextafter(-0.0, 1.0, steps=1)) == 1.0
assert math.nextafter(1.0, 0.0, steps=None) == math.nextafter(1.0, 0.0, steps=1)
assert math.nextafter(1.0, 2.0, steps=1 << 200) == 2.0
assert math.nextafter(1e-323, -1.0, steps=2) == 0.0
assert math.copysign(1.0, math.nextafter(1e-323, -1.0, steps=2)) == 1.0
assert math.nextafter(1e-323, -1.0, steps=3) == -5e-324
assert math.nextafter(-1e-323, 1.0, steps=2) == -0.0
assert math.copysign(1.0, math.nextafter(-1e-323, 1.0, steps=2)) == -1.0
assert math.nextafter(-1e-323, 1.0, steps=3) == 5e-324
try:
    math.nextafter(1.0, 2.0, steps=-1)
    assert False
except ValueError:
    pass
try:
    math.nextafter(1.0, 2.0, bad=1)
    assert False
except TypeError:
    pass

# math.ldexp special values, huge exponents, no kwargs
assert math.ldexp(0.0, 1 << 200) == 0.0
assert math.copysign(1.0, math.ldexp(-0.0, 1 << 200)) == -1.0
assert math.isinf(math.ldexp(float("inf"), -(1 << 200)))
assert math.isnan(math.ldexp(float("nan"), 1 << 200))
assert math.ldexp(1.0, -(1 << 200)) == 0.0
assert math.copysign(1.0, math.ldexp(-1.0, -(1 << 200))) == -1.0
try:
    math.ldexp(1.0, 1 << 200)
    assert False
except OverflowError:
    pass
try:
    math.ldexp(1.0, i=2)
    assert False
except TypeError:
    pass

# math.fsum exact half-way rounding and mixed infinities
assert math.fsum([1e16, 1.0, 1e-16]) == 1e16 + 2.0
assert math.fsum([1e16, 1.0, -1e-16]) == 1e16
assert math.fsum([float("inf"), 1.0]) == float("inf")
assert math.fsum([float("-inf"), 1.0]) == float("-inf")
try:
    math.fsum([float("inf"), float("-inf")])
    assert False
except ValueError:
    pass
try:
    math.fsum([float("inf"), float("-inf"), float("nan")])
    assert False
except ValueError:
    pass
assert math.isnan(math.fsum([float("inf"), float("nan")]))

# math.hypot and math.dist inf/NaN precedence and kwargs rejection
assert math.hypot(float("nan"), float("inf")) == float("inf")
assert math.hypot(float("inf"), float("nan")) == float("inf")
assert math.isnan(math.hypot(float("nan"), 1.0))
assert math.isnan(math.hypot(1.0, float("nan")))
assert math.dist([float("nan"), 0.0], [0.0, float("inf")]) == float("inf")
assert math.isnan(math.dist([float("nan"), 0.0], [0.0, 1.0]))
try:
    math.hypot(x=1.0)
    assert False
except TypeError:
    pass

print("math edges ok")
