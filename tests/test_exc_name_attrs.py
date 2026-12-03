"""Regression tests for NameError.name, ImportError.name_from, and getattr AttributeError context."""
import traceback


# 1. NameError keyword constructor
e = NameError("oops", name="foo")
assert e.name == "foo" and e.args == ("oops",)
e_default = NameError("oops")
assert e_default.name is None
try:
    NameError("oops", bad=1)
    assert False, "expected TypeError for invalid NameError kwarg"
except TypeError:
    pass

# 2. Runtime NameError / UnboundLocalError populate .name
def f_global():
    return totally_undefined_var_xyz

try:
    f_global()
except NameError as exc:
    assert exc.name == "totally_undefined_var_xyz", repr(exc.name)

def f_unbound():
    if False:
        local_var_xyz = 1
    return local_var_xyz

try:
    f_unbound()
except UnboundLocalError as exc:
    assert exc.name is None, repr(exc.name)

def f_closure():
    def inner():
        return free_var_xyz
    if False:
        free_var_xyz = 1
    return inner()

try:
    f_closure()
except NameError as exc:
    assert exc.name == "free_var_xyz", repr(exc.name)

def f_del_global():
    global del_missing_xyz
    del del_missing_xyz

try:
    f_del_global()
except NameError as exc:
    assert exc.name == "del_missing_xyz", repr(exc.name)

# 3. ImportError name_from keyword and from-import
ie = ImportError("boom", name="pkg", path="/p", name_from="sym")
assert ie.name == "pkg" and ie.path == "/p" and ie.name_from == "sym"
try:
    from math import floorr
except ImportError as exc:
    assert exc.name == "math", repr(exc.name)
    assert exc.name_from == "floorr", repr(exc.name_from)
    txt = "".join(traceback.format_exception(exc))
    assert "Did you mean: 'floor'?" in txt, txt

# 4. getattr() stamps .name and .obj onto __getattr__-raised AttributeError
class A:
    blech = 1
    def __getattr__(self, attr):
        raise AttributeError()

a = A()
try:
    getattr(a, "bluch")
except AttributeError as exc:
    assert exc.name == "bluch", repr(exc.name)
    assert exc.obj is a, repr(exc.obj)
    txt = "".join(traceback.format_exception(exc))
    assert "Did you mean: 'blech'?" in txt, txt

# 5. getattr() preserves nested AttributeError from __getattribute__
class Inner:
    bluch = 1

class Outer:
    def __getattribute__(self, attr):
        return Inner().blich

try:
    getattr(Outer(), "something")
except AttributeError as exc:
    assert exc.name == "blich", repr(exc.name)
    assert isinstance(exc.obj, Inner), repr(exc.obj)
    txt = "".join(traceback.format_exception(exc))
    assert "Did you mean: 'bluch'?" in txt, txt

print("OK")
