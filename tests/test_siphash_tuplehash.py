import os
import subprocess
import sys

# sys.hash_info exact parity with CPython 3.12
hi = sys.hash_info
print(hi.width, hi.modulus, hi.inf, hi.nan, hi.imag,
      hi.algorithm, hi.hash_bits, hi.seed_bits, hi.cutoff)

# Tuple hash exact parity (including empty tuple and -1 SmallInt sentinel)
for t in [
    (),
    (0,),
    (-1,),
    (-2,),
    (1, 2, 3),
    (-1, 0, 1, -1),
    ((), ((),), (1, (2, 3))),
    (True, False, 0),
    (1.5, -0.0, 0.0),
]:
    print(repr(t), hash(t))

# Verify tuple hash matches across Python int -1 and -2 and handles None
assert hash((-1,)) == hash((-2,))
assert isinstance(hash((True, False, None)), int)

# Deterministic SipHash-1-3 across PYTHONHASHSEED=0 and PYTHONHASHSEED=42
probe = """
import sys
items = [
    "", "a", "ab", "abc", "abcd", "abcde", "abcdef", "abcdefg", "abcdefgh",
    "abcdefghi", "0123456789abcdef0123456789",
    b"", b"a", b"ab", b"abc", b"abcd", b"abcde", b"abcdef", b"abcdefg", b"abcdefgh",
    b"\\x00", b"\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00",
    "caf\\xe9", "\\xff" * 17,
    "\\u0100", "\\u0100\\u0101\\u0102\\u0103\\u0104",
    "\\u2603" * 9, "\\ud800",
    "\\U0001f600", "\\U00010000a\\xe9\\u2603\\U0001f600",
]
print(sys.flags.hash_randomization)
for x in items:
    print(type(x).__name__, hash(x))
print("mv", hash(memoryview(b"abcdefgh12345")))
print("intern", hash(sys.intern("caf\\xe9")) == hash("caf\\xe9"))
print("intern2", hash(sys.intern("\\u2603\\U0001f600")) == hash("\\u2603\\U0001f600"))
print("tup", hash(("abc", b"xyz", "\\u0100", -1)))
"""

for seed in ("0", "42", "123456789"):
    env = dict(os.environ)
    env["PYTHONHASHSEED"] = seed
    out = subprocess.check_output([sys.executable, "-c", probe], env=env, text=True)
    print(f"=== seed={seed} ===")
    print(out, end="")
