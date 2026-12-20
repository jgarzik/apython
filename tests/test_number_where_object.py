# An int or a float is not a heap object.  Each case here hands one to code
# that expects an object -- a callable, an exception, a module, a container --
# and every one has to be refused (or accepted) the way CPython does it.
import sys


def f():
    return 1


# --- sys.settrace / sys.setprofile: stored as given, fails when first
# called, and is then unset.
sys.settrace(5)
got = sys.gettrace()
try:
    f()
    err = None
except TypeError as e:
    err = str(e)
after = sys.gettrace()
sys.settrace(None)
print("settrace(5):", got, err, after)

try:
    sys.setprofile(1.5)
    f()
    err = None
except TypeError as e:
    err = str(e)
after = sys.getprofile()
sys.setprofile(None)
print("setprofile(1.5):", err, after)

sys.settrace(5); sys.settrace(6); sys.settrace(None)
sys.setprofile(None)
print("replaced:", sys.gettrace(), sys.getprofile())


# --- a local trace function that is a number: the next event calls it.
def tracer(frame, event, arg):
    return 7

sys.settrace(tracer)
try:
    f()
    err = None
except TypeError as e:
    err = str(e)
sys.settrace(None)
print("local trace 7:", err, sys.gettrace())


# --- frame.f_trace takes any value and gives it back.
fr = sys._getframe()
fr.f_trace = 5
a = fr.f_trace
fr.f_trace = 2.5
b = fr.f_trace
fr.f_trace = None
print("f_trace:", a, b, fr.f_trace)


# --- a profile function whose answer is a number: the answer is dropped.
sys.setprofile(lambda *a: 5)
f()
sys.setprofile(None)
print("profile result dropped")


# --- raise E, where E.__new__ answers a number.
for value in (5, 1.5):
    class E(Exception):
        __new__ = lambda cls, *a, value=value: value
    try:
        raise E
    except TypeError:
        print("raise E -> TypeError")


# --- __mro_entries__ that is not callable.
for value in (5, 1.5, "s"):
    class X:
        __mro_entries__ = value
    try:
        class Y(X()):
            pass
        print("no error")
    except TypeError as e:
        print("__mro_entries__:", e)


# --- throw() on an async generator's awaitables.
async def ag():
    yield 1

for value in (5, 1.5, "s", object()):
    aw = ag().__anext__()
    try:
        aw.throw(value)
        print("no error")
    except TypeError as e:
        print("anext.throw:", e)
    g = ag()
    aw = g.athrow(ValueError)
    try:
        aw.throw(value)
        print("no error")
    except TypeError as e:
        print("athrow.throw:", e)

aw = ag().__anext__()
try:
    aw.throw(KeyError("k"))
except KeyError as e:
    print("anext.throw(KeyError):", e)


# --- _sre.compile with arguments of the wrong type.
import _sre
for args in ((5, 5, 5, 5, 5, 5),
             ("a", 0, 5, 0, {}, ()),
             ("a", 0, (1,), 0, {}, ()),
             ("a", 0, [1], 0, 5, ()),
             ("a", 0, [1], 0, [], ()),
             ("a", 0, [1], 0, {}, 5),
             ("a", 0, [1], 0, {}, []),
             (5, 0, [1], 0, {}, ()),
             (1.5, 0, [1], 0, {}, ()),
             (float("nan"), 0, [1], 0, {}, ()),
             ([1], 0, [1], 0, {}, ())):
    try:
        _sre.compile(*args)
        print("no error")
    except TypeError as e:
        print("_sre.compile:", e)


# --- sys.modules holding a number.
sys.modules["zz_number_module"] = 5
try:
    from zz_number_module import a
    print("no error")
except ImportError:
    print("from 5 import a -> ImportError")
import zz_number_module
print("import:", zz_number_module)
for value in (1.5, object(), "text"):
    sys.modules["zz_number_module"] = value
    try:
        from zz_number_module import a
        print("no error")
    except ImportError as e:
        print("from", type(value).__name__, "import a:", e)
del sys.modules["zz_number_module"]


# --- staticmethod / classmethod wrapping a number.
import gc

print(staticmethod(5).__get__(5), staticmethod(1.5).__get__(None, int))
class K:
    s = staticmethod(5)
    cm = classmethod(5)
    cmf = classmethod(1.5)
class L(K):
    def through_super(self):
        return super().s
    def cm_through_super(self):
        return super().cm
    def cm_call_through_super(self):
        return super().cm()
print(K.s, K().s, L().through_super())
for call in (lambda: K.s(), lambda: K().s()):
    try:
        call()
        print("no error")
    except TypeError as e:
        print("staticmethod(5)():", e)

# Bound method over an immediate int or float via classmethod.
print("K.cm:", repr(K.cm), K.cm.__func__, K.cm.__self__)
print("K().cm:", repr(K().cm), K().cm.__func__, K().cm.__self__)
print("K.cmf:", repr(K.cmf), K.cmf.__func__, K.cmf.__self__)
print("super().cm:", repr(L().cm_through_super()), L().cm_through_super().__func__)
print("cm eq/hash:", K.cm == K.cm, K.cm == classmethod(5.0).__get__(None, K),
      K.cm != K.cmf, hash(K.cm) == hash(K.cm))
print("cm attrs:", K.cm.bit_length(), K.cm.real, K.cmf.is_integer(),
      K.cm.__doc__ == int.__doc__, hasattr(K.cm, "nope"))
print("cm dir has __func__:", "__func__" in dir(K.cm))
print("cm.__get__:", repr(classmethod(5).__get__(K)),
      repr(classmethod(5).__get__(0)),
      repr(classmethod(5).__get__(0, 5)))
print("cm(f).__get__(0, 5):", repr(classmethod(f).__get__(0, 5)),
      classmethod(lambda x: x).__get__(0, 5)())

for label, call in (
    ("K.cm()", lambda: K.cm()),
    ("K().cm()", lambda: K().cm()),
    ("K.cmf()", lambda: K.cmf()),
    ("super().cm()", lambda: L().cm_call_through_super()),
    ("classmethod(5).__get__(K)()", lambda: classmethod(5).__get__(K)()),
):
    try:
        call()
        print("no error")
    except TypeError as e:
        print(label + ":", e)

# Exercise profile hook and GC traverse/clear on a bound method over a number.
sys.setprofile(lambda *a: None)
try:
    K.cm()
except TypeError as e:
    print("profiled K.cm():", e)
sys.setprofile(None)
tmp_m = K.cm
del tmp_m
gc.collect()

# Delegated getset miss (__name__ on im_func=5) and descriptor attribute via getattr().
import types
print("cm nested repr:", repr(types.MethodType(K.cm, 1)))
print("cm hasattr __name__:", hasattr(K.cm, "__name__"),
      getattr(K.cm, "__name__", "missing"))
try:
    _ = K.cm.__name__
    print("no error")
except AttributeError as e:
    print("K.cm.__name__:", e)

class _FuncWithProp:
    def __call__(self):
        pass
_fp = _FuncWithProp()
_fp.p = property(lambda self: 99)
_mp = types.MethodType(_fp, 1)
print("method_getattr_prop_same:", type(_mp.p) is property,
      type(getattr(_mp, "p")) is property)

print("done")
