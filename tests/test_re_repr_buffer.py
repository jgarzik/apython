import array
import copy
import re

# 1. Pattern repr (flags, quotes, bytes, long truncation, unknown flags)
assert repr(re.compile("random pattern")) == "re.compile('random pattern')"
assert repr(re.compile("random pattern", re.I)) == "re.compile('random pattern', re.IGNORECASE)"
assert repr(re.compile("random pattern", re.I | re.S | re.X)) == (
    "re.compile('random pattern', re.IGNORECASE|re.DOTALL|re.VERBOSE)"
)
assert repr(re.compile("random pattern", re.U)) == "re.compile('random pattern')"
assert repr(re.compile("random pattern", re.I | re.S | re.U)) == (
    "re.compile('random pattern', re.IGNORECASE|re.DOTALL)"
)
assert repr(re.compile("(?i)pattern")) == "re.compile('(?i)pattern', re.IGNORECASE)"
assert repr(re.compile("random pattern", 0x123000)) == "re.compile('random pattern', 0x123000)"
assert repr(re.compile("random pattern", 0x123000 | re.I)) == (
    "re.compile('random pattern', re.IGNORECASE|0x123000)"
)
assert repr(re.compile(b"bytes pattern")) == "re.compile(b'bytes pattern')"
assert repr(re.compile(b"bytes pattern", re.A)) == "re.compile(b'bytes pattern', re.ASCII)"
assert repr(re.compile(b"bytes pattern", re.L)) == "re.compile(b'bytes pattern', re.LOCALE)"

long_pat = "Very %spattern" % ("long " * 1000)
r_long = repr(re.compile(long_pat))
assert len(r_long) < 300, len(r_long)
assert r_long[:30] == "re.compile('Very long long lon", r_long[:40]
r_long_i = repr(re.compile(long_pat, re.I))
assert r_long_i.endswith(", re.IGNORECASE)"), r_long_i

# 2. Buffer protocol subjects (memoryview, array)
mv = memoryview(b"abc123def")
m = re.search(rb"\d+", mv)
assert m is not None and m.group() == b"123"
assert re.match(rb"abc", mv).group() == b"abc"
assert re.fullmatch(rb"[a-z0-9]+", mv).group() == b"abc123def"
assert re.findall(rb"[a-z]+", mv) == [b"abc", b"def"]
assert re.split(rb"\d+", mv) == [b"abc", b"def"]

arr = array.array("B", b"")
assert re.match(rb"x", arr) is None
arr2 = array.array("B", b"hello 42")
assert re.search(rb"\d+", arr2).group() == b"42"

# 3. Pattern copy / deepcopy identity and ordering TypeError
p = re.compile("abc")
assert copy.copy(p) is p
assert copy.deepcopy(p) is p
try:
    _ = p < re.compile("def")
except TypeError:
    pass
else:
    raise AssertionError("Pattern < Pattern did not raise TypeError")

print("OK")
