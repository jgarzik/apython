"""Differential tests for types.MappingProxyType comparison, repr/str, and |."""

from types import MappingProxyType

d = {"a": 1, "b": 2}
mp = MappingProxyType(d)
mp2 = MappingProxyType({"a": 1, "b": 2})
mp3 = MappingProxyType({"a": 1})

print("mp == d:", mp == d, "d == mp:", d == mp)
print("mp != d:", mp != d, "d != mp:", d != mp)
print("mp == mp:", mp == mp, "mp == mp2:", mp == mp2, "mp == mp3:", mp == mp3)
print("mp != mp3:", mp != mp3, "mp == 42:", mp == 42, "42 == mp:", 42 == mp)

# Mutation visibility through proxy
d["c"] = 3
print("after mut:", mp == mp2, mp == {"a": 1, "b": 2, "c": 3})

# Separate repr and str
print("repr:", repr(mp3))
print("str:", str(mp3))

# Reflected custom __eq__
class CustomEq:
    def __eq__(self, other):
        return ("custom", dict(other))

print("custom eq:", mp3 == CustomEq(), CustomEq() == mp3)

# Ordering raises TypeError
try:
    _ = mp3 < {"a": 2}
    print("lt: no error")
except TypeError:
    print("lt: TypeError")

# Exception propagation during comparison
class Boom:
    def __eq__(self, other):
        raise ValueError("boom")

try:
    _ = MappingProxyType({"k": Boom()}) == {"k": 1}
    print("boom: no error")
except ValueError as e:
    print("boom:", str(e))

# PEP 584 union operator |
print("mp | d:", mp3 | {"b": 2})
print("d | mp:", {"b": 2} | mp3)
print("mp | mp:", mp3 | MappingProxyType({"b": 2}))
