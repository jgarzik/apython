# Regression tests for builtin subclass __format__, solid_base __new__, and int.from_bytes
import enum

# 1. Empty format spec on builtin subclasses calls __str__ (Python 3.12)
class MyInt(int):
    def __str__(self):
        return "FIRST"

class MyFloat(float):
    def __str__(self):
        return "FIRST"

class MyStr(str):
    def __str__(self):
        return "item.test"

assert format(MyInt(1), "") == "FIRST", repr(format(MyInt(1), ""))
assert f"{MyInt(1)}" == "FIRST"
assert format(MyFloat(4.4), "") == "FIRST", repr(format(MyFloat(4.4), ""))
assert f"{MyFloat(4.4)}" == "FIRST"
assert format(MyStr("third"), "") == "item.test", repr(format(MyStr("third"), ""))
assert f"{MyStr('third')}" == "item.test"

# str subclass non-empty width spec left-aligns by default
class PlainStrSub(str):
    pass

assert format(PlainStrSub("third"), "10") == "third     ", repr(format(PlainStrSub("third"), "10"))

# 2. Multiple-inheritance mixin before static base (solid_base __new__ check)
class MixIn:
    pass

class Color(MixIn, int, enum.Enum):
    RED = 1
    GREEN = 2

assert Color.RED == 1 and isinstance(Color.RED, MixIn) and isinstance(Color.RED, int)

# 3. IntEnum.from_bytes delegates to cls(val), returning the enum member
class Stooges(enum.IntEnum):
    LARRY = 1
    CURLY = 2
    MOE = 3

assert Stooges.from_bytes(b"\x03", "big") is Stooges.MOE

print("OK")
