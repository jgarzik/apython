import _imp
import importlib.machinery
import io
import os
import subprocess
import sys

# 1. Core bootstrap and stdlib modules load through FrozenImporter by default
assert _imp.is_frozen("_frozen_importlib")
assert _imp.is_frozen("_frozen_importlib_external")
assert _imp.is_frozen("zipimport")
assert _imp.is_frozen("os")
assert _imp.is_frozen("__hello__")
assert _imp.is_frozen("__phello__")
assert _imp.is_frozen("__phello__.spam")
assert _imp.is_frozen("__hello_only__")
assert not _imp.is_frozen("nonexistent_frozen_mod")
assert not _imp.is_frozen("")

names = _imp._frozen_module_names()
for expected in ("_frozen_importlib", "_frozen_importlib_external", "zipimport",
                 "os", "posixpath", "os.path", "site", "__hello__", "__phello__",
                 "__phello__.spam", "__hello_only__"):
    assert expected in names, expected

assert os.__spec__.loader is importlib.machinery.FrozenImporter

# 2. find_frozen withdata=False and withdata=True
info = _imp.find_frozen("__hello__")
assert info == (None, False, "__hello__"), info
info_pkg = _imp.find_frozen("__phello__")
assert info_pkg == (None, True, "__phello__"), info_pkg
info_only = _imp.find_frozen("__hello_only__")
assert info_only == (None, False, None), info_only
info_data = _imp.find_frozen("__hello__", withdata=True)
assert isinstance(info_data[0], memoryview) and len(info_data[0]) > 0
assert info_data[1] is False and info_data[2] == "__hello__"

# 3. is_frozen_package and get_frozen_object
assert _imp.is_frozen_package("__phello__") is True
assert _imp.is_frozen_package("__hello__") is False
try:
    _imp.is_frozen_package("no_such_frozen")
    assert False
except ImportError as e:
    assert e.name == "no_such_frozen"

co = _imp.get_frozen_object("__hello__")
assert co.co_filename == "<frozen __hello__>"
ns = {}
exec(co, ns)
assert ns["initialized"] is True

# 4. _override_frozen_modules_for_tests toggles stdlib/test modules while keeping bootstrap
_imp._override_frozen_modules_for_tests(-1)
try:
    assert _imp.is_frozen("_frozen_importlib") is True
    assert _imp.is_frozen("zipimport") is True
    assert _imp.is_frozen("__hello__") is False
    assert _imp.find_frozen("__hello__") is None
    assert _imp._frozen_module_names() == [
        "_frozen_importlib", "_frozen_importlib_external", "zipimport"
    ]
finally:
    _imp._override_frozen_modules_for_tests(0)
assert _imp.is_frozen("__hello__") is True

# 5. -X frozen_modules=off / on / invalid
r_off = subprocess.run(
    [sys.executable, "-X", "frozen_modules=off", "-c",
     "import _imp, os, importlib.machinery; "
     "print(len(_imp._frozen_module_names()), os.__spec__.loader is importlib.machinery.FrozenImporter)"],
    capture_output=True, text=True, check=True,
)
assert r_off.stdout.strip() == "3 False", repr(r_off.stdout)

r_on = subprocess.run(
    [sys.executable, "-X", "frozen_modules=on", "-c",
     "import _imp, os, importlib.machinery; "
     "print(_imp.is_frozen('__hello__'), os.__spec__.loader is importlib.machinery.FrozenImporter)"],
    capture_output=True, text=True, check=True,
)
assert r_on.stdout.strip() == "True True", repr(r_on.stdout)

r_bad = subprocess.run(
    [sys.executable, "-X", "frozen_modules=bogus", "-c", "pass"],
    capture_output=True, text=True,
)
assert r_bad.returncode != 0
assert "frozen_modules" in r_bad.stderr, repr(r_bad.stderr)

# 6. Function __module__ is snapshotted at creation, not read dynamically from globals
g = {"__name__": "initial_mod"}
exec("def fn(): pass", g)
f = g["fn"]
assert f.__module__ == "initial_mod"
g["__name__"] = "renamed_mod"
assert f.__module__ == "initial_mod"
del f.__module__
assert f.__module__ is None

g2 = {}
exec("def fn2(): pass", g2)
assert g2["fn2"].__module__ is None
g2["__name__"] = "added_later"
assert g2["fn2"].__module__ is None

# 7. str subclasses are accepted by _imp frozen lookups (e.g. pdb._ModuleTarget)
class StrSub(str):
    pass

assert _imp.is_frozen(StrSub("__hello__")) is True
assert _imp.is_frozen(StrSub("not_a_frozen_mod")) is False
assert _imp.find_frozen(StrSub("__hello__")) == (None, False, "__hello__")
assert _imp.find_frozen(StrSub("not_a_frozen_mod")) is None

print("OK")
