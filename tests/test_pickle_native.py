# Regression tests for native built-in _pickle module.
import gc
import inspect
import io
import pickle
import pydoc
import types
import _pickle
import sys

# 1. Native module types, descriptors, & exports
print("OK native descriptors",
      isinstance(_pickle.Pickler.dump, types.MethodDescriptorType),
      isinstance(_pickle.Unpickler.load, types.MethodDescriptorType),
      isinstance(_pickle.dump, types.BuiltinFunctionType),
      isinstance(_pickle.loads, types.BuiltinFunctionType))
for name in (
    "PickleBuffer", "PickleError", "PicklingError", "UnpicklingError",
    "Pickler", "Unpickler", "dump", "dumps", "load", "loads",
):
    assert hasattr(_pickle, name), f"missing {name}"
print("OK exports")

print("OK same types",
      pickle.PickleBuffer is _pickle.PickleBuffer,
      pickle.PickleError is _pickle.PickleError,
      pickle.PicklingError is _pickle.PicklingError,
      pickle.UnpicklingError is _pickle.UnpicklingError,
      pickle.Pickler is _pickle.Pickler,
      pickle.Unpickler is _pickle.Unpickler)

# 2. Signatures & pydoc bound/unbound method summaries
expected_sig = "(file, protocol=None, fix_imports=True, buffer_callback=None)"
print("OK Pickler sig", str(inspect.signature(_pickle.Pickler)) == expected_sig)

class SubP(_pickle.Pickler):
    pass
print("OK SubP sig", str(inspect.signature(SubP)) == expected_sig)

def summary_line(obj):
    return pydoc.plain(pydoc.TextDoc().document(obj)).splitlines()[0]

p_doc = _pickle.Pickler(io.BytesIO())
print("OK unbound dump",
      summary_line(_pickle.Pickler.dump)
      == "dump(self, obj, /) unbound _pickle.Pickler method")
print("OK bound dump",
      summary_line(p_doc.dump)
      == "dump(obj, /) method of _pickle.Pickler instance")
print("OK module", _pickle.Pickler.__module__, _pickle.Unpickler.__module__)

# 3. Immutability
for tp in (_pickle.Pickler, _pickle.Unpickler):
    try:
        tp.foo = "bar"
        print("FAIL immutable", tp)
    except TypeError as e:
        print("OK immutable", "immutable" in str(e))

# 4. Uninitialized instances
p0 = _pickle.Pickler.__new__(_pickle.Pickler)
u0 = _pickle.Unpickler.__new__(_pickle.Unpickler)
try:
    p0.dump(1)
    print("FAIL p0.dump")
except _pickle.PicklingError:
    print("OK p0.dump PicklingError")

print("OK p0.clear_memo", p0.clear_memo() is None)
print("OK p0.fast/bin", p0.fast, p0.bin)

try:
    u0.load()
    print("FAIL u0.load")
except _pickle.UnpicklingError:
    print("OK u0.load UnpicklingError")

print("OK u0.find_class", u0.find_class("builtins", "int") is int)

for fn in (
    lambda: p0.dispatch_table,
    lambda: p0.persistent_id,
    lambda: u0.persistent_load,
):
    try:
        fn()
        print("FAIL uninit attr")
    except AttributeError:
        print("OK uninit AttributeError")

# 5. Unpickler.memo and Pickler.memo validation (issue 18339)
u = _pickle.Unpickler(io.BytesIO())
try:
    u.memo = object
    print("FAIL u.memo object")
except TypeError:
    print("OK u.memo TypeError")

try:
    u.memo = {-1: None}
    print("FAIL u.memo -1")
except ValueError:
    print("OK u.memo ValueError")

try:
    u.memo = {"bad": None}
    print("FAIL u.memo str key")
except TypeError:
    print("OK u.memo str key TypeError")

u.memo = {1: "hello"}
print("OK u.memo valid")

p = _pickle.Pickler(io.BytesIO())
try:
    p.memo = object
    print("FAIL p.memo object")
except TypeError:
    print("OK p.memo TypeError")
try:
    p.memo = {1: "bad"}
    print("FAIL p.memo bad val")
except TypeError:
    print("OK p.memo bad val TypeError")

# 6. persistent_id / persistent_load validation and subclass hooks
for obj, attr in ((p, "persistent_id"), (u, "persistent_load")):
    try:
        setattr(obj, attr, 123)
        print("FAIL non-callable", attr)
    except TypeError:
        print("OK non-callable", attr)

class CustomPickler(_pickle.Pickler):
    def persistent_id(self, obj):
        if obj == ("SENTINEL",):
            return "S1"
        return None

class CustomUnpickler(_pickle.Unpickler):
    def persistent_load(self, pid):
        if pid == "S1":
            return ("SENTINEL",)
        raise _pickle.UnpicklingError("bad pid")

buf = io.BytesIO()
CustomPickler(buf).dump([("SENTINEL",), 42])
res = CustomUnpickler(io.BytesIO(buf.getvalue())).load()
print("OK custom persistent", res == [("SENTINEL",), 42])

# 7. C _pickle UnpicklingError semantics
try:
    _pickle.loads(b"")
    print("FAIL empty")
except EOFError:
    print("OK empty EOFError")

for bad in (b"N(.", b"N(2", b"c\nlog\n.", b"cmath\n\n.", b"\x80\x04cmath\n\n.", b"\x95", b"\x96"):
    try:
        _pickle.loads(bad)
        print("FAIL bad", bad)
    except _pickle.UnpicklingError:
        print("OK bad UnpicklingError")

try:
    _pickle.loads(b"\x8c\x00\x8c\x03log\x93.")
    print("FAIL stack_global empty mod")
except ValueError:
    print("OK stack_global ValueError")

try:
    _pickle.loads(b"\x8c\x04math\x8c\x00\x93.")
    print("FAIL stack_global empty name")
except AttributeError:
    print("OK stack_global AttributeError")

# 8. Protocol 0-5 roundtrip with PickleBuffer and subclass __slots__
class SlottedPickler(_pickle.Pickler):
    __slots__ = ("tag",)
    def __init__(self, file, tag, **kw):
        super().__init__(file, **kw)
        self.tag = tag

for proto in range(pickle.HIGHEST_PROTOCOL + 1):
    buffers = []
    out = io.BytesIO()
    if proto >= 5:
        sp = SlottedPickler(out, "ok", protocol=proto, buffer_callback=buffers.append)
        payload = [1, "a", _pickle.PickleBuffer(bytearray(b"xyz"))]
        sp.dump(payload)
        got = _pickle.loads(out.getvalue(), buffers=buffers)
        assert got[0] == 1 and got[1] == "a" and bytes(got[2]) == b"xyz"
        assert sp.tag == "ok"
    else:
        sp = SlottedPickler(out, "ok", protocol=proto)
        sp.dump({"k": [1, 2, 3]})
        got = _pickle.loads(out.getvalue())
        assert got == {"k": [1, 2, 3]}
gc.collect()
print("OK roundtrip 0..5")

# 9. Pickler subclass releases pickled objects on dealloc (no memo leak)
import weakref
class _TrackedObj:
    pass
class _SubPickler(_pickle.Pickler):
    pass
_o = _TrackedObj()
_wr = weakref.ref(_o)
_p = _SubPickler(io.BytesIO())
_p.dump(_o)
del _o, _p
gc.collect()
print("OK subclass dealloc releases memo", _wr() is None)

# 10. dispatch_table set before super().__init__() works and does not leak
_dt = {int: lambda x: (int, (x + 1,))}
class _EarlyDTPickler(_pickle.Pickler):
    def __init__(self, f):
        self.dispatch_table = _dt
        super().__init__(f)
_ebuf = io.BytesIO()
_ep = _EarlyDTPickler(_ebuf)
print("OK early dt", _ep.dispatch_table is _dt)
_ep.dump(10)
print("OK early dt result", _pickle.loads(_ebuf.getvalue()) == 11)
