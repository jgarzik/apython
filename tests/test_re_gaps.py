# Regex engine conformance gaps:
# 1. GROUPREF_EXISTS with > 100 groups (mark index clobber).
# 2. RANGE_UNI_IGNORE against supplementary-plane uppercase ranges (Deseret).
# 3. Bytes template invalid group name ASCII escaping (\xHH).
# 4. finditer scanner keeping a buffer export alive until released.
# 5. Deep non-recursive repeats: (a|b)*?c, (x)*, (x)*y, (x)*?y, and wide
#    lookbehind (?<=((.{128}){128}){128}).
import gc
import re

# --- 1. GROUPREF_EXISTS with 200 groups
pat1 = "|".join("x(?P<a%d>%x)y" % (i, i) for i in range(1, 201))
m1 = re.match("(?:%s)(?(200)z|t)" % pat1, "xc8yz")
print("groupref_exists_else:", m1.span() if m1 else None)
m2 = re.match("(?:%s)(?(200)z)" % pat1, "xc8yz")
print("groupref_exists:", m2.span() if m2 else None)

# --- 2. Supplementary-plane case-insensitive range (Deseret)
print("deseret range:",
      bool(re.match(r"[\U00010400-\U00010427]", "\U00010428", re.I)),
      bool(re.match(r"[\U00010428-\U0001044f]", "\U00010400", re.I)))

# --- 3. Bytes template invalid group name escaping
try:
    re.sub(b"(?P<a>x)", b"\\g<\xc2\xb5>", b"x")
except re.error as e:
    print("bytes group err:", e.msg)

# --- 4. finditer pins buffer on bytearray until freed
b = bytearray(b"x")
it = re.finditer(b"a", b)
try:
    b.extend(b"x" * 400)
    print("keep_buffer: no error")
except BufferError:
    print("keep_buffer: BufferError")
list(it)
del it
gc.collect()
b.extend(b"x" * 400)
print("after release len:", len(b))

# --- 5. Deep repeats without hitting regex recursion limit
print("bug_418626:", re.search("(a|b)*?c", 10000 * "ab" + "cd").end(0))
print("stack_overflow_1:", re.match("(x)*", 50000 * "x").group(1))
print("stack_overflow_2:", re.match("(x)*y", 50000 * "x" + "y").group(1))
print("stack_overflow_3:", re.match("(x)*?y", 50000 * "x" + "y").group(1))
s = "x" * 2_500_000
print("lookbehind:",
      re.search(r"(?<=((.{%d}){%d}){%d})" % (128, 128, 128), s).span(),
      re.search(r"(?<!((.{%d}){%d}){%d})" % (128, 128, 128), s).span())
print("done")
