import _imp
import marshal
import os
import sys
import tempfile
import types
import warnings

# 1. _imp.get_frozen_object(name, data=None)
for label, args in [
    ("no_data", ("x",)),
    ("none_data", ("x", None)),
    ("bad_marshal", ("x", b"6'\xd5Cu\x12")),
    ("empty_bytes", ("x", b"")),
    ("not_code", ("x", marshal.dumps(123))),
    ("valid_code", ("x", marshal.dumps(compile("1 + 1", "<t>", "eval")))),
    ("bad_type", ("x", 123)),
]:
    try:
        res = _imp.get_frozen_object(*args)
        print("frozen", label, "OK", type(res).__name__, eval(res))
    except Exception as exc:
        print("frozen", label, type(exc).__name__, str(exc), getattr(exc, "name", None))

# 2. _imp.create_dynamic embedded NUL validation (CPython 3.12.9+)
if sys.version_info >= (3, 12, 9):
    class _SpecNullName:
        name = "a\x00b"
        origin = "abc"

    class _SpecNullOrigin:
        name = "abc"
        origin = "a\x00b"

    for spec in (_SpecNullName(), _SpecNullOrigin()):
        try:
            _imp.create_dynamic(spec)
        except ValueError as exc:
            assert "embedded null character" in str(exc), repr(str(exc))
        else:
            raise AssertionError("expected ValueError for embedded null")

# 3. from <mod> import * with non-str in __all__ or __dict__
class _StrSub(str):
    pass

m_all = types.ModuleType("_imp_gap_all")
m_all.__all__ = [b"bad"]
sys.modules["_imp_gap_all"] = m_all
ns = {}
try:
    exec("from _imp_gap_all import *", ns)
except Exception as exc:
    print("star_all_bytes", type(exc).__name__, str(exc), b"bad" in ns)

m_all_int = types.ModuleType("_imp_gap_all_int")
m_all_int.__all__ = [123]
sys.modules["_imp_gap_all_int"] = m_all_int
try:
    exec("from _imp_gap_all_int import *", {})
except Exception as exc:
    print("star_all_int", type(exc).__name__, str(exc))

m_dict = types.ModuleType("_imp_gap_dict")
m_dict.__dict__[b"bad"] = 1
sys.modules["_imp_gap_dict"] = m_dict
ns = {}
try:
    exec("from _imp_gap_dict import *", ns)
except Exception as exc:
    print("star_dict_bytes", type(exc).__name__, str(exc), b"bad" in ns)

m_noname = types.ModuleType("_imp_gap_noname")
m_noname.__dict__[123] = 1
del m_noname.__name__
sys.modules["_imp_gap_noname"] = m_noname
try:
    exec("from _imp_gap_noname import *", {})
except Exception as exc:
    print("star_noname", type(exc).__name__, str(exc))

m_badname = types.ModuleType("_imp_gap_badname")
m_badname.__name__ = 99
m_badname.__all__ = [b"bad"]
sys.modules["_imp_gap_badname"] = m_badname
try:
    exec("from _imp_gap_badname import *", {})
except Exception as exc:
    print("star_badname", type(exc).__name__, str(exc))

m_sub = types.ModuleType("_imp_gap_sub")
m_sub.__all__ = [_StrSub("ok")]
m_sub.ok = 42
sys.modules["_imp_gap_sub"] = m_sub
ns = {}
exec("from _imp_gap_sub import *", ns)
print("star_str_sub", ns.get("ok"))

for k in (
    "_imp_gap_all",
    "_imp_gap_all_int",
    "_imp_gap_dict",
    "_imp_gap_noname",
    "_imp_gap_badname",
    "_imp_gap_sub",
):
    sys.modules.pop(k, None)

# 4 & 5. Module AttributeError circular-import messages
pkg = types.ModuleType("_imp_gap_pkg")

class _Spec:
    _initializing = True
    _uninitialized_submodules = ["child"]

pkg.__spec__ = _Spec()
try:
    getattr(pkg, "missing")
except AttributeError as exc:
    print("attr_init", str(exc), exc.name, exc.obj is pkg)

pkg.__spec__._initializing = False
try:
    getattr(pkg, "child")
except AttributeError as exc:
    print("attr_uninit_sub", str(exc), exc.name, exc.obj is pkg)

try:
    getattr(pkg, "other")
except AttributeError as exc:
    print("attr_plain", str(exc), exc.name, exc.obj is pkg)

# 6. Submodule import from an unwritable (__slots__-only) non-ModuleType package
with tempfile.TemporaryDirectory() as tmpdir:
    pkg_dir = os.path.join(tmpdir, "_imp_gap_unwritable")
    os.mkdir(pkg_dir)
    with open(os.path.join(pkg_dir, "__init__.py"), "w", encoding="utf-8") as f:
        f.write(
            "import sys\n"
            "class MyMod:\n"
            "    __slots__ = ['__builtins__', '__cached__', '__doc__',\n"
            "                 '__file__', '__loader__', '__name__',\n"
            "                 '__package__', '__path__', '__spec__']\n"
            "    def __init__(self):\n"
            "        for attr in self.__slots__:\n"
            "            setattr(self, attr, globals()[attr])\n"
            "sys.modules[__name__] = MyMod()\n"
        )
    with open(os.path.join(pkg_dir, "x.py"), "w", encoding="utf-8") as f:
        f.write("VALUE = 7\n")
    sys.path.insert(0, tmpdir)
    try:
        import _imp_gap_unwritable as unwritable
        with warnings.catch_warnings(record=True) as caught:
            warnings.simplefilter("always")
            from _imp_gap_unwritable import x
        print(
            "unwritable",
            type(unwritable).__name__,
            type(x).__name__,
            x.VALUE,
            [w.category.__name__ for w in caught],
        )
    finally:
        sys.path.remove(tmpdir)
        sys.modules.pop("_imp_gap_unwritable.x", None)
        sys.modules.pop("_imp_gap_unwritable", None)
