"""What the library makes of a NaN: how one is written, and which one cmath and
math.atan2 hand back."""
import cmath
import math

NAN = float("nan")
NEG = -NAN
assert math.copysign(1, NEG) == -1


def show(x):
    if x != x:
        return "-nan" if math.copysign(1, x) < 0 else "+nan"
    return repr(x)


# A NaN is written without its sign, unless a sign was asked for.
for v in (NAN, NEG):
    print([f % v for f in ("%f", "%g", "%e", "%r", "%s", "%+f", "% g", "%08.2f",
                           "%-8g|", "%F", "%G", "%.0f", "%#g")])
    print([b"%f" % v, b"%+g" % v, b"%10.3e" % v])
    print([format(v, s) for s in ("", "f", "g", "e", "n", "%", "+", " ", "+.2f",
                                  "010", ">8", "*^9.1f", "#", ".3", "F", ",")])
    print("{0} {0!r} {0:+.1f}".format(v), f"{v} {v:g}", v.hex(), repr(v), str(v))
    for c in (complex(v, 1), complex(1, v), complex(v, v)):
        print(repr(c), str(c), format(c, ""), format(c, "+.2f"), format(c, ".3"))

KINDS = [-math.inf, -2.5, -0.0, 0.0, 2.5, math.inf, NAN, NEG]
FUNCS = "acos acosh asin asinh atan atanh cos cosh exp log log10 phase polar " \
        "sin sinh sqrt tan tanh".split()


def pair(r):
    if isinstance(r, complex):
        r = (r.real, r.imag)
    elif isinstance(r, float):
        r = (r,)
    return " ".join(map(show, r))


for name in FUNCS:
    f = getattr(cmath, name)
    for x in KINDS:
        for y in KINDS:
            if x == x and y == y:
                continue
            print(name, show(x), show(y), "->", pair(f(complex(x, y))))

for x in KINDS:
    for y in KINDS:
        if x != x or y != y:
            print("rect", show(x), show(y), "->", pair(cmath.rect(x, y)))
            print("atan2", show(x), show(y), "->", show(math.atan2(x, y)))

# What is not a NaN is still libm's answer, or an error.
for name in FUNCS:
    f = getattr(cmath, name)
    for z in (complex(math.inf, 0.0), complex(0.0, math.inf), complex(-math.inf, -0.0),
              complex(math.inf, math.inf), complex(0.0, -0.0)):
        try:
            print(name, z, pair(f(z)))
        except (ValueError, OverflowError) as e:
            print(name, z, type(e).__name__, e)
