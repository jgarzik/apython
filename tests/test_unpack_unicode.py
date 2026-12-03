# Regression test for UNPACK_SEQUENCE and UNPACK_EX on non-ASCII strings

a, b = "\xe0\xdf"
assert a == "\xe0" and b == "\xdf", (a, b)

x, y, z = "\u0430\u0431\U0001d49c"
assert (x, y, z) == ("\u0430", "\u0431", "\U0001d49c")

head, *mid, tail = "\xe0\xdf\u0430\U0001d49c"
assert head == "\xe0" and mid == ["\xdf", "\u0430"] and tail == "\U0001d49c"

# Wrong count on non-ASCII string must report code-point count, not byte count
try:
    p, q, r = "\xe0\xdf"
    assert False
except ValueError as e:
    assert "got 2" in str(e), str(e)

print("OK")
