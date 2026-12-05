# Regression tests for str.format_map buffer growth, conversions, format specs,
# and mapping dispatch.

from collections import defaultdict

# 1. Heap buffer overflow when literal characters follow an expansion that fills
#    or exceeds the initial (len(fmt) + 64) buffer, then triggers another realloc.
tmpl = "{a}" + ("x" * 120) + "{b}" + ("y" * 200) + "{{" + "}}" + "{c}"
out = tmpl.format_map({"a": "A" * 2000, "b": "B" * 3000, "c": "C" * 500})
print(len(out), out[:5], out[-5:])

# Repeat with many literal-after-expansion cycles to stress realloc boundaries.
parts = []
for i in range(40):
    parts.append(f"{{k{i}}}" + ("." * 100) + "{{}}")
big_tmpl = "".join(parts)
big_map = {f"k{i}": chr(65 + (i % 26)) * 200 for i in range(40)}
big_out = big_tmpl.format_map(big_map)
print(len(big_out), big_out.count("{}"))

# 2. Values larger than 65535 bytes must not be truncated to 16 bits.
huge = "Z" * 70000
res = "head:{v}:tail".format_map({"v": huge})
print(len(res), res[:6], res[-6:])

# 3. Conversions (!r, !s, !a) and format specs (including nested specs).
print("{x!r} {x!s} {u!a}".format_map({"x": "hi", "u": "caf\xe9"}))
print("{n:06d} {s:>{w}}".format_map({"n": 42, "s": "ok", "w": 5}))

# 4. Custom __format__ and dict subclasses with __missing__.
class CustomFmt:
    def __format__(self, spec):
        return f"<{spec}>"

print("{c:abc}".format_map({"c": CustomFmt()}))
dd = defaultdict(lambda: 99)
print("{missing}".format_map(dd))

# 5. Error handling: KeyError carries missing key, positional fields rejected,
#    unmatched braces rejected.
for fmt, m in [
    ("{nope}", {}),
    ("{}", {"": 1}),
    ("{0}", {"0": 1}),
    ("{", {}),
    ("}", {}),
]:
    try:
        fmt.format_map(m)
    except Exception as e:
        print(type(e).__name__, e.args)
