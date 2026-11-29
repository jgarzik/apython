"""Differential tests for Phase 3 builtin callable types, binding, and non-binding C-function wrappers."""
import gc
import io
import os
import pickle
import tempfile
import types

# 1. Exact callable types
assert type(len) is types.BuiltinFunctionType
assert type(str.upper) is types.MethodDescriptorType
assert type(int.__add__) is types.WrapperDescriptorType
assert type("".upper) is types.BuiltinMethodType
assert type("".upper) is types.BuiltinFunctionType
assert type(int.from_bytes) is types.BuiltinMethodType
assert type((1).__add__) is types.MethodWrapperType
assert type((1).__add__).__name__ == "method-wrapper"
assert type(types.MethodType(len, "a")) is types.MethodType
print("types_ok")

# 2. Attributes and descriptors on each type
assert "".upper.__self__ == ""
assert "".upper.__name__ == "upper"
assert "".upper.__qualname__ == "str.upper"
assert "".upper.__module__ is None
assert not hasattr("".upper, "__get__")
assert not hasattr("".upper, "__objclass__")

assert int.from_bytes.__self__ is int
assert int.from_bytes.__name__ == "from_bytes"
assert int.from_bytes.__qualname__ == "int.from_bytes"
assert int.from_bytes.__module__ is None
assert not hasattr(int.from_bytes, "__get__")

assert (1).__add__.__self__ == 1
assert (1).__add__.__name__ == "__add__"
assert (1).__add__.__qualname__ == "int.__add__"
assert (1).__add__.__objclass__ is int
assert not hasattr((1).__add__, "__get__")

assert hasattr(str.upper, "__get__")
assert str.upper.__objclass__ is str
assert not hasattr(str.upper, "__self__")

assert hasattr(int.__add__, "__get__")
assert int.__add__.__objclass__ is int
assert not hasattr(int.__add__, "__self__")

for attr in ("__objclass__", "__get__", "__name__", "__qualname__"):
    assert attr in dir(types.MethodDescriptorType), f"MethodDescriptorType missing {attr}"
    assert attr in dir(types.WrapperDescriptorType), f"WrapperDescriptorType missing {attr}"
for attr in ("__self__", "__name__", "__qualname__", "__module__"):
    assert attr in dir(types.BuiltinMethodType), f"BuiltinMethodType missing {attr}"
for attr in ("__self__", "__objclass__", "__name__", "__qualname__"):
    assert attr in dir(types.MethodWrapperType), f"MethodWrapperType missing {attr}"
print("attrs_ok")

# 3. Equality and hashing
a = [1, 2]
b = [1, 2]
assert a.append == a.append
assert a.append != b.append
assert hash(a.append) == hash(a.append)
assert "".upper == "".upper
assert hash("".upper) == hash("".upper)
assert (1).__add__ == (1).__add__
assert (1).__add__ != (2).__add__
assert hash((1).__add__) == hash((1).__add__)
print("eq_hash_ok")

# 4. Calling bound builtins (positional + kwargs) and method-wrappers
assert "a,b,c".split(",", maxsplit=1) == ["a", "b,c"]
assert int.from_bytes(b"\x01\x00", "big", signed=False) == 256
assert (10).__add__(5) == 15
f_upper = "hello".upper
assert f_upper() == "HELLO"
f_add = (20).__add__
assert f_add(22) == 42
print("calls_ok")

# 5. Repr shapes
assert repr((1).__add__).startswith("<method-wrapper '__add__' of int object at 0x")
assert repr("".upper).startswith("<built-in method upper of str object at 0x")
assert repr(int.from_bytes).startswith("<built-in method from_bytes of type object at 0x")
assert repr(types.MethodType(len, "a")) == "<bound method len of 'a'>"
print("repr_ok")

# 6. Pickling bound builtins
p = pickle.loads(pickle.dumps("hello".upper))
assert p() == "HELLO"
print("pickle_ok")

# 7. GC cycle collection with bound builtin
class _MyList(list):
    pass
ml = _MyList([1, 2])
ml.f = ml.append
del ml
gc.collect()
print("gc_ok")

# 8. Non-binding io.open as class attribute
assert type(io.open) is types.BuiltinFunctionType
assert not hasattr(io.open, "__get__")
assert io.open.__name__ == "open"
assert io.open.__module__ == "_io"

class _Opener:
    open = io.open

fd, path = tempfile.mkstemp()
os.close(fd)
try:
    o = _Opener()
    with o.open(path, "w") as fh:
        fh.write("hello-io")
    with o.open(path, "r") as fh:
        assert fh.read() == "hello-io"
finally:
    os.unlink(path)
print("io_open_ok")
