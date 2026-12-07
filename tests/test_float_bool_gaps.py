import math
import warnings
from fractions import Fraction

# 1. float_mod signed zero and infinity handling (also affects fractions)
for a, b in [
    (-1.0, -1.0),
    (1.0, -1.0),
    (-1.0, 1.0),
    (1.0, 1.0),
    (-0.0, -1.0),
    (-0.0, 1.0),
    (0.0, -1.0),
    (0.1, float("inf")),
    (-0.1, float("inf")),
    (0.1, float("-inf")),
    (-0.1, float("-inf")),
    (0.0, float("inf")),
    (-0.0, float("inf")),
    (0.0, float("-inf")),
    (-0.0, float("-inf")),
    (float("inf"), 1.0),
    (float("inf"), float("inf")),
    (float("nan"), 1.0),
    (1.0, float("nan")),
]:
    r = a % b
    if math.isnan(r):
        print("mod:", a, b, "nan")
    else:
        print("mod:", a, b, repr(r), math.copysign(1.0, r))

print("frac mod inf:", repr(Fraction(1, 10) % float("inf")))
print("frac mod -inf:", repr(Fraction(-1, 10) % float("-inf")))

# 2. float_pow signed zero on underflow of negative base to odd negative power
for a, b in [
    (-2.0, -2001.0),
    (-2.0, -2000.0),
    (-2.0, -1075.0),
    (-1.0, -2001.0),
    (-1.0, -2000.0),
]:
    r = a ** b
    print("pow:", a, b, repr(r), math.copysign(1.0, r))

# 3. hash(nan) matches object.__hash__(nan)
class FSub(float):
    pass

for v in (float("nan"), FSub("nan")):
    print("hash nan eq object:", hash(v) == object.__hash__(v))

# 4. float.fromhex exact rounding on subnormals, normals, overflow, underflow
hex_cases = [
    "0x0.ffffffffffffecp-1022",
    "0x0.ffffffffffffe8p-1022",
    "0x0.ffffffffffffe80000000001p-1022",
    "0x0.fffffffffffff8p-1022",
    "0x0.00000000000008p-1022",
    "0x0.000000000000080000000001p-1022",
    "0x0.00000000000018p-1022",
    "0x0.0000000000001p-1022",
    "0x1p-1074",
    "0x1p-1075",
    "0x1.00000000000001p-1075",
    "-0x0.ffffffffffffecp-1022",
    "0x1.fffffffffffffp+1023",
    "0x1.fffffffffffff7fffffffffffp+1023",
    "0x0.0p0",
    "-0x0.0p0",
    "0x1p-999999999999999999999",
    "-0x1p-999999999999999999999",
    "1.8p3",
    "  +0x1.0p0  ",
    "inf",
    "-infinity",
]
for s in hex_cases:
    v = float.fromhex(s)
    print("fromhex:", s.strip(), v.hex(), math.copysign(1.0, v))

for bad_ovf in ("0x1p+1024", "0x1.fffffffffffff8p+1023", "0x1p+999999999999999999999"):
    try:
        float.fromhex(bad_ovf)
        print("fromhex ovf: NO ERROR", bad_ovf)
    except OverflowError:
        print("fromhex ovf: OverflowError", bad_ovf)

# 5. ~bool DeprecationWarning (runtime, compile-time fold, bool.__invert__)
for label, fn in [
    ("var False", lambda: ~([False][0])),
    ("var True", lambda: ~([True][0])),
    ("eval False", lambda: eval("~False")),
    ("eval True", lambda: eval("~True")),
    ("dunder True", lambda: bool.__invert__(True)),
]:
    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always")
        res = fn()
        print("bool invert:", label, res, len(w) == 1 and issubclass(w[0].category, DeprecationWarning))

with warnings.catch_warnings(record=True) as w:
    warnings.simplefilter("always")
    res = int.__invert__(True)
    print("int invert True:", res, len(w))
