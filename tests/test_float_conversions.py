"""Regression tests for float() on str/bytes/bytearray subclasses, buffers, and __index__."""
import array


class CustomStr(str):
    pass


class CustomBytes(bytes):
    pass


class CustomByteArray(bytearray):
    pass


class CustomStrWithFloat(str):
    def __float__(self):
        return 9.5


class MyIndex:
    def __init__(self, v):
        self.v = v

    def __index__(self):
        return self.v


assert float(CustomStr("3.14")) == 3.14
assert float(CustomBytes(b"3.14")) == 3.14
assert float(CustomByteArray(b"3.14")) == 3.14
assert float(CustomStrWithFloat("1.5")) == 9.5
assert float(memoryview(b"12.3")[1:4]) == 2.3
assert float(memoryview(b"12.3")[0:2]) == 12.0
assert float(array.array("b", b"3.14")) == 3.14

# Non-contiguous memoryview raises TypeError
try:
    float(memoryview(b"1234")[::2])
    assert False, "expected TypeError for strided memoryview"
except TypeError:
    pass

# __index__ fallback (small int, big int, overflow)
assert float(MyIndex(42)) == 42.0
assert float(MyIndex(-7)) == -7.0
assert float(MyIndex(10**30)) == 1e30
try:
    float(MyIndex(10**400))
    assert False, "expected OverflowError for huge __index__"
except OverflowError:
    pass

print("OK")
