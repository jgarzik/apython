# 1. math.gamma / math.lgamma poles (0.0, -0.0, negative integers) must raise
#    ValueError ('math domain error'), not OverflowError.
# 2. math.hypot accuracy and inf/nan/overflow/underflow edge cases.

import math

# 1. gamma and lgamma domain vs range errors
for fn_name in ("gamma", "lgamma"):
    fn = getattr(math, fn_name)
    for x in [0.0, -0.0, -1.0, -2.0, -1e16, -1e300, -1.79e308,
              float("-inf"), float("inf"), float("nan"),
              0.5, -0.5, 5.0, 172.0, 1e-309, -1e-309]:
        try:
            r = fn(x)
            out = ("ok", "nan" if math.isnan(r) else ("inf" if math.isinf(r) else f"{r:.12g}"))
        except Exception as e:
            out = (type(e).__name__, str(e))
        print(fn_name, repr(x), out)

# 2. hypot accuracy and edge cases
HYPOT_CASES = [
    (float.fromhex("0x1.e930b9cd99035p+29"), float.fromhex("0x1.5a1030e18dff9p+30")),
    (float.fromhex("0x1.538816d48a13fp+29"), float.fromhex("0x1.7967c5ca43e16p+29")),
    (float.fromhex("0x1.ee7dbd9565899p+29"), float.fromhex("0x1.7ab4d6fc6e4b4p+29")),
    (float.fromhex("0x1.89d8c423ea0c6p+29"), float.fromhex("0x1.d35dcfe902bc3p+29")),
    (1e308, 1e308),
    (1e-320, 1e-320),
    (0.0, -0.0),
    (float("inf"), float("nan")),
    (float("nan"), float("-inf")),
    (float("nan"), 1.0),
]
for x, y in HYPOT_CASES:
    r = math.hypot(x, y)
    print("hypot2", repr(x), repr(y), "nan" if math.isnan(r) else repr(r))

print("hypot_n", repr(math.hypot(1e308, 1e308, 1e308)))
print("hypot_sub", repr(math.hypot(1e-320, 1e-320, 1e-320)))
print("hypot_inf_nan", repr(math.hypot(1.0, float("nan"), float("-inf"))))
