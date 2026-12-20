"""a // b for floats: from the remainder, never from the rounded quotient."""
import hashlib
import math
import operator
import random

for a, b in ((1.0, 0.1), (6.0, 0.2), (0.3, 0.1), (-1.0, 0.1), (1.0, -0.1), (1e16, 0.1),
             (5e-324, -2.0), (-5e-324, 2.0), (5e-324, 2.0), (-1e-320, 3.0), (1.0, -1e308),
             (0.0, 1.0), (-0.0, 1.0), (0.0, -1.0), (-0.0, -1.0), (4.0, 2.0), (-4.0, 2.0),
             (math.inf, 1.0), (1.0, math.inf), (-1.0, math.inf), (1.0, -math.inf),
             (math.nan, 1.0), (1.0, math.nan), (math.inf, math.inf), (1e308, 1e-308)):
    print(a, b, a // b, divmod(a, b), a % b)
print(7 // 0.1, 1 // 0.1, 1.0 // 1, divmod(1, 0.1), True // 0.1, (2**70) // 0.1)
print((1.0).__floordiv__(0.1), (0.1).__rfloordiv__(1.0), operator.floordiv(1.0, 0.1))


def hot(a, b):
    return a // b


x = 1.0
x //= 0.1
print(x, [hot(1.0, 0.1) for _ in range(60)][-1])
for f in (lambda: 1.0 // 0.0, lambda: divmod(1.0, 0), lambda: 1.0 // -0.0, lambda: 1.0 // "a"):
    try:
        print(f())
    except (ZeroDivisionError, TypeError) as e:
        print(type(e).__name__, e)

# The same bits over many pairs, and (a // b) * b + a % b near a.
random.seed(11)
h = hashlib.sha256()
for _ in range(20000):
    k = random.random()
    if k < 0.5:
        a, b = random.randint(-999, 999) / 10, random.randint(1, 99) / random.choice((10, -10, 100))
    elif k < 0.8:
        a, b = random.gauss(0, 1) * 10.0**random.randint(-300, 300), random.gauss(0, 1) * 10.0**random.randint(-300, 300)
    else:
        a, b = random.uniform(-9, 9), random.uniform(-9, 9)
    q, r = divmod(a, b)
    assert q == a // b or q != q, (a, b)
    h.update((q.hex() + r.hex() + (a // b).hex()).encode())
print(h.hexdigest())
