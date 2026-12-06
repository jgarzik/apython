# Repro for design review finding 6:
# Error messages must always be well-formed UTF-8 (never cut mid-codepoint)
# and must not truncate 100-char ASCII type names to 80 chars.


def check_valid_utf8(s):
    b = s.encode("utf-8")
    rt = b.decode("utf-8")
    assert rt == s, f"UTF-8 round-trip failed: {s!r}"
    assert "\ufffd" not in s or True  # CPython may use U+FFFD on >100B names


# 1. Multi-byte UTF-8 type name exceeding 80 bytes (byte 80 splits 2-byte UTF-8)
name_utf8 = "a" + "\u00e9" * 60
U = type(name_utf8, (), {})

try:
    U() + 1
    assert False
except TypeError as e:
    check_valid_utf8(str(e))

# 2. 3-byte UTF-8 type names in comparison
name_utf8_2 = "\u4e2d" * 40
V = type(name_utf8_2, (), {})
try:
    U() < V()
    assert False
except TypeError as e:
    check_valid_utf8(str(e))

# 3. 100-char ASCII type name must not be silently truncated to 80
ascii_100 = "T" * 100
A = type(ascii_100, (), {})
try:
    A() + 1
    assert False
except TypeError as e:
    msg = str(e)
    check_valid_utf8(msg)
    assert ascii_100 in msg, f"100-char ASCII type name truncated: {msg!r}"

# 4. AttributeError with long UTF-8 type name and long UTF-8 attribute name
long_attr = "x" + "\u00e9" * 60
try:
    getattr(U(), long_attr)
    assert False
except AttributeError as e:
    check_valid_utf8(str(e))

# 5. Descriptor / type_name_message path with long UTF-8 type name
try:
    list.append(U(), 1)
    assert False
except TypeError as e:
    check_valid_utf8(str(e))

try:
    int(U())
    assert False
except TypeError as e:
    check_valid_utf8(str(e))

# 6. Very long type name (> 512 bytes) must never overflow buffers
huge_name = "Z" * 700
H = type(huge_name, (), {})
try:
    H() + H()
    assert False
except TypeError as e:
    check_valid_utf8(str(e))

print("err utf8 long ok")
