"""cmath and complex ** to the last bit, in every special case and with CPython's errors."""
import cmath
import hashlib
import math
import random

NAMES = "sqrt exp log log10 acos asin atan cos sin tan acosh asinh atanh cosh sinh tanh phase polar".split()


def hexed(v):
    if isinstance(v, complex):
        return f"{v.real.hex()},{v.imag.hex()}"
    if isinstance(v, tuple):
        return "|".join(x.hex() for x in v)
    return v.hex()


def show(f, *a):
    try:
        return hexed(f(*a))
    except (ValueError, OverflowError, ZeroDivisionError) as e:
        return f"{type(e).__name__}: {e}"


inf, nan = math.inf, math.nan
S = (-inf, -1.5, -0.0, 0.0, 1.5, inf, nan)
for n in NAMES:
    f = getattr(cmath, n)
    print(n)
    for x in S:
        print("   ", *(show(f, complex(x, y)) for y in S))
print("rect")
for x in S:
    print("   ", *(show(cmath.rect, x, y) for y in S))

# Where the usual formula overflows, underflows or cancels.
big, tiny = 1.7976931348623157e308, 5e-324
E = (big, big / 3, 1e200, 710.0, 709.5, 1.0, 0.75, 1e-8, 1e-170, 2.2e-308, tiny, 0.0)
for n in NAMES:
    f = getattr(cmath, n)
    h = hashlib.sha256()
    for x in E:
        for y in E:
            for z in (complex(x, y), complex(-x, y), complex(x, -y), complex(-x, -y)):
                h.update(show(f, z).encode())
    print(n, h.hexdigest()[:16], show(f, complex(big, big)), show(f, complex(1.0, 1e-170)), show(f, complex(1, 0)))

random.seed(3)
zs = []
for i in range(1500):
    m = random.choice((0, 1, 5, 150))
    zs.append(complex(random.gauss(0, 1) * 10.0**random.randint(-m, m), random.gauss(0, 1) * 10.0**random.randint(-m, m)))
for n in NAMES:
    h = hashlib.sha256()
    for z in zs:
        h.update(show(getattr(cmath, n), z).encode())
    print(n, h.hexdigest()[:16])
for name, f in (("rect", lambda z, w: cmath.rect(z.real, z.imag)), ("log base", cmath.log), ("pow real", lambda z, w: z**w.real), ("pow int", lambda z, w: z ** random.randint(-101, 101)),
                ("rpow", lambda z, w: abs(z.real) ** w)):
    h = hashlib.sha256()
    for z, w in zip(zs, reversed(zs)):
        h.update(show(f, z, w).encode())
    print(name, h.hexdigest()[:16])

print(show(cmath.log, 0, 2), show(cmath.log, 0, complex(inf, 1)), show(cmath.log, 0, 0), show(cmath.log, 2, 1))
print(show(lambda: 1e300 ** complex(1.5e300, 1)), show(lambda: 2 ** complex(1, nan)), show(lambda: 0j ** -1))
print(show(lambda: (2 + 0j) ** complex(0, inf)), show(lambda: (1 + 1j) ** 1e308), show(lambda: 1e200j**2))


def err(f, *a, **k):
    try:
        print(f.__name__, f(*a, **k))
    except Exception as e:
        print(f.__name__, type(e).__name__, e)


err(cmath.rect, 1)
err(cmath.rect, "a", 1)
err(cmath.rect, 1, "a")
err(cmath.log)
err(cmath.log, 1, 2, 3)
err(cmath.log, 1, "a")
err(cmath.isclose, a=1, b=1)
err(cmath.isclose, 1)
err(cmath.isclose, 1, 2, 3)
err(cmath.isclose, 1, "b")
err(cmath.isclose, 1, 1, rel_tol="x")
