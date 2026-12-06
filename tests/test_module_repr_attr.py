# Regression tests for ModuleType.__repr__ delegation to
# importlib._bootstrap._module_repr and uninitialized module AttributeError.
import sys
import types
import importlib.machinery

# 1. Uninitialized module: repr and missing attribute message.
m = types.ModuleType.__new__(types.ModuleType)
assert repr(m) == "<module '?'>", repr(m)
try:
    _ = m.not_here
    assert False, "expected AttributeError"
except AttributeError as e:
    assert str(e) == "module has no attribute 'not_here'", str(e)

# 2. Module with loader, filename, and spec.
class BareLoader:
    pass

m2 = types.ModuleType("foo")
assert repr(m2) == "<module 'foo'>", repr(m2)
m2.__loader__ = BareLoader
assert repr(m2) == f"<module 'foo' ({BareLoader!r})>", repr(m2)

m3 = types.ModuleType("foo")
m3.__file__ = "bar.py"
assert repr(m3) == "<module 'foo' from 'bar.py'>", repr(m3)

m4 = types.ModuleType("foo")
del m4.__name__
m4.__file__ = "bar.py"
assert repr(m4) == "<module '?' from 'bar.py'>", repr(m4)

spec = importlib.machinery.ModuleSpec("foo", None, is_package=True)
spec.submodule_search_locations = ["bar"]
m5 = types.ModuleType("foo")
m5.__spec__ = spec
assert repr(m5) == "<module 'foo'>", repr(m5)

# 3. Builtin module repr preserved.
assert repr(sys) == "<module 'sys' (built-in)>", repr(sys)

print("module_repr_attr: ok")
