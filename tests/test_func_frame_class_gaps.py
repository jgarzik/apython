"""Conformance tests for func.__builtins__, frame repr, abc __subclasses__, __set_name__ notes/order, __mro_entries__ error, classmethod/staticmethod."""

import abc
import re
import sys


# 1. FunctionType inherits active frame's builtins when globals lacks '__builtins__'
safe_builtins = {"None": None, "sentinel": 12345}
ns = {"type": type, "__builtins__": safe_builtins}
exec(
    "def f3(): return sentinel\n"
    "f4 = type(f3)(f3.__code__, {})\n",
    ns,
)
print("f3 builtins is safe:", ns["f3"].__builtins__ is safe_builtins)
print("f4 builtins is safe:", ns["f4"].__builtins__ is safe_builtins)
print("f4 call uses safe:", ns["f4"]())
print("f4 globals empty:", ns["f4"].__globals__)

# 2. frame.__repr__ format
def check_frame():
    fr = sys._getframe()
    r, ln = repr(fr), fr.f_lineno
    pat = r"^<frame at 0x[0-9a-fA-F]+, file '.*', line \d+, code check_frame>$"
    print("frame repr matches:", bool(re.match(pat, r)), "line ok:", f"line {ln}," in r)

check_frame()

# 3. ABCMeta.__subclasscheck__ calls __subclasses__ and validates/propagates
for i, bad_fn in enumerate((None, lambda x: [], lambda: 42, lambda: [42])):
    class S(metaclass=abc.ABCMeta):
        __subclasses__ = bad_fn
    try:
        issubclass(int, S)
        print("UNEXPECTED abc ok", i)
    except TypeError:
        print("abc bad subclasses TypeError:", i)

class CustomSubErr(Exception):
    pass

def raise_sub():
    raise CustomSubErr("boom")

class S2(metaclass=abc.ABCMeta):
    __subclasses__ = raise_sub

try:
    issubclass(int, S2)
    print("UNEXPECTED abc custom ok")
except CustomSubErr as e:
    print("abc custom err:", str(e))

# 4. __set_name__ runs before __init_subclass__ and attaches __notes__ on error
class DescrOK:
    def __set_name__(self, owner, name):
        self.owner = owner
        self.name = name

class BaseInit:
    def __init_subclass__(cls):
        cls.seen_owner = cls.d.owner
        cls.seen_name = cls.d.name

class ChildInit(BaseInit):
    d = DescrOK()

print("set_name before init_subclass:", ChildInit.seen_owner is ChildInit, ChildInit.seen_name)

class DescrBoom:
    def __set_name__(self, owner, name):
        1 / 0

try:
    class FailingCls:
        attr = DescrBoom()
except ZeroDivisionError as e:
    notes = getattr(e, "__notes__", None)
    print("set_name note has names:",
          notes is not None and "FailingCls" in notes[0]
          and "attr" in notes[0] and "DescrBoom" in notes[0])

# 5. type() direct call with __mro_entries__ base
class MroBase:
    def __mro_entries__(self, bases):
        return ()

try:
    type("Bad", (MroBase(),), {})
except TypeError as e:
    print("mro_entries type() msg:", "MRO entry resolution; use types.new_class()" in str(e))

# 6. classmethod / staticmethod repr and nested classmethod binding
def sample():
    pass

cm = classmethod(sample)
sm = staticmethod(sample)
print("cm repr ok:", repr(cm) == f"<classmethod({sample!r})>")
print("sm repr ok:", repr(sm) == f"<staticmethod({sample!r})>")
class _SubCM(classmethod):
    pass

class _SubSM(staticmethod):
    pass

print("cm uninit repr:", repr(_SubCM.__new__(_SubCM)))
print("sm uninit repr:", repr(_SubSM.__new__(_SubSM)))

class MyCM:
    def __init__(self, fn):
        self.fn = fn
    def __get__(self, obj, owner=None):
        if owner is None:
            owner = type(obj)
        return lambda: owner

class Target:
    @classmethod
    @MyCM
    def f2(cls):
        return cls

    @classmethod
    @classmethod
    def f4(cls):
        return cls

print("nested cm f2:", Target.f2() is Target, Target().f2() is Target)
print("nested cm f4:", Target.f4() is Target, Target().f4() is Target)
