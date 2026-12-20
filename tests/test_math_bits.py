"""math's own algorithms to the last bit: gamma, lgamma, hypot, dist, log of an int."""
import hashlib
import math
import random

T = (5e-324, 2.2250738585072014e-308, 1e-21, 1e-20, 0.5, 1.0, 1.5, 2.0, 2.5, 3.7, 4.9999, 5.0, 5.5, 22.0,
     23.0, 23.5, 100.25, 139.9, 140.1, 170.5, 171.6, 171.7, 199.5, 200.5, 1e15, 1e16, 1e300,
     1.7976931348623157e308, math.inf, math.nan, 0.0)


def show(f, *a):
    try:
        return f(*a).hex()
    except (ValueError, OverflowError) as e:
        return f"{type(e).__name__}: {e}"


for x in T:
    for v in (x, -x):
        print(repr(v), show(math.gamma, v), show(math.lgamma, v), show(math.degrees, v), show(math.radians, v))
for v in (-1.0, -2.0, -1.5, -3.25, -100.5, -170.5, -180.5, -184.25, -200.5, -201.5, -1e15 - 0.5):
    print(v, show(math.gamma, v), show(math.lgamma, v))

tiny, big = 5e-324, 1.7976931348623157e308
for c in ((), (0.0,), (-3.0,), (3.0, 4.0), (tiny,) * 4, (tiny, 3 * tiny), (1e-310, 2e-310, 3e-310),
          (big,), (big, big), (big / 2,) * 3, (1e200,) * 9, (1e-200,) * 9, (1.0, 1e-8), (0.1,) * 10,
          (math.inf, math.nan), (math.nan, 1.0), (-math.inf, 2.0), tuple(range(40)), (2, True, 2.5)):
    print(len(c), show(math.hypot, *c), show(math.dist, c, (0,) * len(c)))

for n in (1, 2, 10, 2**53 + 1, 2**63, 2**64 - 1, 10**30, 2**1023, 2**1024 - 2**970, 2**1024 - 2**970 - 1,
          2**1024, 3 * 2**1030, 10**400 + 1, 2**5000 + 2**4947, 2**5000 + 2**4947 + 1, 0, -5, -10**400):
    print(n.bit_length(), show(math.log, n), show(math.log2, n), show(math.log10, n), show(math.log, n, 7))

# The rest by the hash of their bits.
random.seed(5)
r = random.Random(7)
h = {}
for i in range(6000):
    m = random.choice((1, 10, 300))
    v = [random.gauss(0, 1) * 10.0**random.randint(-m, m) for _ in range(4)]
    x = random.uniform(-190, 190)
    n = random.getrandbits(random.randint(1, 3000)) + 1
    for k, t in (("gamma", show(math.gamma, x)), ("lgamma", show(math.lgamma, x) + show(math.lgamma, abs(v[0]) + 1)),
                 ("hypot", show(math.hypot, *v) + show(math.hypot, *v[:2])), ("dist", show(math.dist, v[:3], v[1:])),
                 ("log", show(math.log, n) + show(math.log2, n) + show(math.log10, n)), ("degrees", show(math.degrees, v[0]))):
        h.setdefault(k, hashlib.sha256()).update(t.encode())
for k, v in h.items():
    print(k, v.hexdigest()[:16])

print("-- arguments")


def err(f, *a, **k):
    try:
        print(f.__name__, f(*a, **k))
    except Exception as e:
        print(f.__name__, type(e).__name__, e)


err(math.isclose, a=1, b=1)
err(math.isclose, 1)
err(math.isclose, 1, 2, 3)
err(math.isclose, 1, "b", rel_tol="x")
err(math.isclose, 1, 1, rel_tol="x")
err(math.isclose, 1, 1, abs_tol=-1)
err(math.isclose, 1, 2, nope=1)
err(math.nextafter, 1, 2, 3)
err(math.nextafter, 1)
err(math.nextafter, 1, "b")
err(math.nextafter, 1, 2, step=1)
err(math.nextafter, 1, 2, steps=-1)
err(math.nextafter, 1, 2, steps=3)
err(math.perm, 5)
err(math.perm, 5, None)
err(math.perm, -5)
err(math.perm, -5, None)
err(math.perm, -5, 1)
err(math.perm, 2**70)
err(math.factorial, 2**70)
err(math.factorial, 2**63)
