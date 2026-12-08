# Regression test: builtins slot-wrapper / exception __init__ parity for
# doctest.DocTestFinder().find(builtins) and unbound builtin dunders.
import builtins
import doctest

tests = doctest.DocTestFinder().find(builtins)
print("in_range:", 830 < len(tests) < 860)

# Spot-check newly exposed builtin dunder descriptors and their docs.
checks = [
    (bytearray, "__eq__"),
    (bytearray, "__lt__"),
    (bytearray, "__str__"),
    (bytearray, "__sizeof__"),
    (complex, "__eq__"),
    (complex, "__ne__"),
    (memoryview, "__eq__"),
    (memoryview, "__hash__"),
    (slice, "__eq__"),
    (slice, "__lt__"),
    (range, "__lt__"),
    (classmethod, "__repr__"),
    (staticmethod, "__repr__"),
    (super, "__repr__"),
    (type, "__dir__"),
    (type, "__sizeof__"),
    (dict, "__sizeof__"),
    (list, "__sizeof__"),
    (set, "__sizeof__"),
    (int, "__sizeof__"),
    (str, "__sizeof__"),
    (ValueError, "__init__"),
    (FileNotFoundError, "__init__"),
    (BaseExceptionGroup, "__init__"),
    (ImportError, "__str__"),
    (AttributeError, "__str__"),
    (NameError, "__str__"),
    (enumerate, "__class_getitem__"),
]
for cls, name in checks:
    in_dict = name in cls.__dict__
    doc = getattr(cls.__dict__.get(name), "__doc__", None) if in_dict else None
    print(cls.__name__, name, in_dict, isinstance(doc, str) and len(doc) > 0)

# Behavioral spot-checks
print("ba_eq:", bytearray.__eq__(bytearray(b"ab"), b"ab"))
print("ba_lt:", bytearray.__lt__(bytearray(b"a"), b"b"))
print("c_eq:", complex.__eq__(1+2j, 1+2j))
print("c_lt:", complex.__lt__(1+2j, 2+3j))
print("s_eq:", slice.__eq__(slice(1, 2), slice(1, 2)))
print("r_lt:", range.__lt__(range(1), range(2)))
print("mv_eq:", memoryview.__eq__(memoryview(b"hi"), b"hi"))
print("mv_hash:", memoryview.__hash__(memoryview(b"hi")) == hash(b"hi"))
print("eg_cls:", enumerate[int])
