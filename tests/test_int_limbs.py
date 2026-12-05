# Heap integers are sign-magnitude limb arrays.  This walks every operator
# across every limb boundary -- one, two, three limbs (the inline block), four
# (the first exact allocation), and the lengths where GMP takes over from the
# limb loops -- and checks each result against an identity that does not go
# through the operator under test.  The digests make it a differential test
# against CPython as well.
import hashlib
import math

h = hashlib.md5()


def put(v):
    h.update(hex(v).encode())
    h.update(b';')


def lcg(seed):
    x = seed
    while True:
        x = (x * 6364136223846793005 + 1442695040888963407) & 0xFFFFFFFFFFFFFFFF
        yield x


vals = []
for limbs in (1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 33):
    top = 64 * limbs
    for v in ((1 << top) - 1, 1 << (top - 1), (1 << (top - 1)) + 1,
              (1 << top) - (1 << (top // 2)),
              (0xDEADBEEFCAFEF00D << (top - 64)) | 0x1234567,
              (1 << (top - 63)) + 5, (1 << (top - 33)) - 1):
        vals.append(v)
        vals.append(-v)
small = [1, 2, 3, 7, 77, 1000003, (1 << 32) - 1, (1 << 50) - 1, 1 << 50,
         (1 << 63) - 1, 1 << 63, (1 << 64) - 1,
         -1, -2, -1000003, -(1 << 50), -(1 << 63), -((1 << 64) - 1)]

# ---- shifts, and division and multiplication by one limb --------------------
for a in vals:
    for s in (1, 7, 31, 32, 33, 63, 64, 65, 127, 128, 129, 191, 192, 200):
        l = a << s
        assert l >> s == a and l == a * (1 << s)
        r = a >> s
        assert r == a // (1 << s)
        put(l)
        put(r)
    for d in small:
        q, r = divmod(a, d)
        assert q * d + r == a and (0 <= r < d if d > 0 else d < r <= 0)
        assert q == a // d and r == a % d
        put(q)
        put(r)
        p = a * d
        assert p // d == a and p % d == 0
        put(p)
    sq = a * a
    assert sq == abs(a) ** 2 and math.isqrt(sq) == abs(a)
    put(sq)
print('one-limb operators', h.hexdigest())

# ---- long by long -------------------------------------------------------------
for i, a in enumerate(vals):
    for b in vals[i % 7::7]:
        p = a * b
        q, r = divmod(a, b)
        assert q * b + r == a and p // b == a
        assert (a & b) + (a | b) == a + b and (a ^ b) == (a | b) - (a & b)
        assert (a + b) - b == a and (a - b) + b == a
        assert (a < b) == (a - b < 0) and (a == b) == (a - b == 0)
        for v in (p, q, r, a & b, a | b, a ^ b, a + b, a - b):
            put(v)
print('long operators', h.hexdigest())

# ---- unary, hashing, conversions ------------------------------------------------
P = (1 << 61) - 1
for a in vals + small:
    assert -(-a) == a and abs(a) == (a if a >= 0 else -a) and ~a == -a - 1
    m = abs(a) % P
    e = -m if a < 0 else m
    assert hash(a) == (-2 if e == -1 else e)
    s = str(a)
    assert int(s) == a and int(hex(a), 16) == a and int(bin(a), 2) == a
    n = (a.bit_length() + 8) // 8
    assert int.from_bytes(a.to_bytes(n, 'little', signed=True), 'little', signed=True) == a
    assert int.from_bytes(a.to_bytes(n, 'big', signed=True), 'big', signed=True) == a
    if a.bit_length() <= 1000:
        f = float(a)
        assert f == a or abs(int(f) - a) <= abs(a) >> 52
        h.update(f.hex().encode())
    put(len(s))
print('unary and conversions', h.hexdigest())

# ---- true division: rounded once, half to even -----------------------------------
g = lcg(7)


def rnd(maxbits):
    bits = next(g) % maxbits + 1
    v = ((next(g) << 64) | next(g)) & ((1 << bits) - 1)
    k = next(g) % 8
    if k == 0:
        v = (1 << bits) - 1
    elif k == 1:
        v = 1 << (bits - 1)
    elif k == 2:
        v = (1 << (bits - 1)) + 1
    elif k == 3:
        v = v >> (bits // 2) << (bits // 2)
    return -v if next(g) & 1 else v


for i in range(20000):
    a = rnd(140)
    b = rnd(70) or 3
    h.update((a / b).hex().encode())
for k in range(53, 64):
    for d in (1, 3, 5, 7, 1 << 20, (1 << 63) + 1, (1 << 64) - 1):
        for e in (-1, 0, 1):
            # a quotient exactly halfway between two doubles, and one off it
            h.update((((1 << k) + (1 << (k - 53)) + e) * d / d).hex().encode())
            h.update((-((1 << k) + 3 * (1 << (k - 53)) + e) * d / d).hex().encode())
print('true division', h.hexdigest())
print(1 / 3, -1 / 3, (1 << 127) / 3, ((1 << 128) - 1) / 1, 7 / ((1 << 64) - 1),
      0 / -1, (1 << 64) / (1 << 63), 10**18 / 10**9, 123456789123456789 / 1000)

# ---- results that cross back into the immediate range ------------------------------
big = 1 << 200
for v in (0, 1, -1, (1 << 50) - 1, -(1 << 50), 1 << 50, -(1 << 50) - 1):
    for r in ((big + v) - big, (big * 3 + v) % big if v >= 0 else v, (v * big) // big,
              (v << 150) >> 150, (big | v) ^ big if v >= 0 else v, -(-v)):
        assert r == v and type(r) is int and hash(r) == hash(v)
        d = {v: 'k'}
        assert d[r] == 'k'
print('normalisation ok')
