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
             (1.5, 0, [1], 0, {}, ())):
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
print(staticmethod(5).__get__(5), staticmethod(1.5).__get__(None, int))
class K:
    s = staticmethod(5)
class L(K):
    def through_super(self):
        return super().s
print(K.s, K().s, L().through_super())
for call in (lambda: K.s(), lambda: K().s()):
    try:
        call()
        print("no error")
    except TypeError as e:
        print("staticmethod(5)():", e)
try:
    classmethod(5).__get__(K)()
except TypeError as e:
    print("classmethod(5):", e)

print("done")
