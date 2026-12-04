# Differential regression tests for the object model: type creation, custom
# MRO, descriptor precedence, super(), function/cell attributes, property,
# and member descriptors.

import types


# 1. Set-only data descriptor does not shadow instance dict on read.
class SetOnly:
    def __set__(self, inst, val):
        inst.__dict__["x"] = val * 10


class HasSetOnly:
    x = SetOnly()


obj = HasSetOnly()
obj.x = 7
print("set_only_read", obj.x)


# 2. @classmethod @property chaining.
class ClsProp:
    @classmethod
    @property
    def tag(cls):
        return f"cls:{cls.__name__}"


print("cls_prop", ClsProp.tag, ClsProp().tag)


# 3. Custom mro() and __getattribute__ -> __getattr__ fallback.
class CustomMRO(type):
    def mro(cls):
        return [cls, object]


class CM(metaclass=CustomMRO):
    def __getattr__(self, name):
        return f"fallback:{name}"


print("custom_mro", CM.__mro__ == (CM, object), CM().missing)


# 4. Shadowed super() and super subclasses + __class__ scoping.
class Base:
    def greet(self):
        return "base"


class Sub(Base):
    def greet(self):
        return "sub->" + super().greet()


def test_shadowed_super():
    class A:
        def f(self):
            return "A"

    class B(A):
        def f(self):
            return super().f()

    orig = super
    try:
        globals()["super"] = lambda: type("Fake", (), {"f": lambda self: "SHADOWED"})()
        print("shadowed_super", B().f())
    finally:
        del globals()["super"]
    print("normal_super", B().f())


test_shadowed_super()


class MySuper(super):
    pass


class S1:
    def m(self):
        return 42


class S2(S1):
    def m(self):
        return MySuper(S2, self).m()


print("super_subclass", S2().m())


# 5. Function attributes, dir(method), and cell comparison.
def sample(a):
    return a


sample.extra = 123
print("func_dict", sample.__dict__, "extra" in dir(sample))
del sample.extra
print("func_del", sample.__dict__)
for attr in ("__globals__", "__closure__", "__builtins__"):
    try:
        setattr(sample, attr, {})
        print("BAD_SET", attr)
    except AttributeError:
        print("READONLY_OK", attr)


class Holder:
    def meth(self):
        pass


Holder.meth.tag = "m"
print("dir_method", "tag" in dir(Holder().meth))

c1 = types.CellType(1)
c2 = types.CellType(1)
c3 = types.CellType(2)
print("cell_cmp", c1 == c2, c1 != c3, c1 < c3, c3 > c1)


# 6. property doc AttributeError swallowing and __set_name__ arity.
class BadDoc:
    @property
    def __doc__(self):
        raise AttributeError("no doc")

    def __call__(self, inst):
        return 1


p = property(BadDoc())
print("prop_doc", p.__doc__)
try:
    p.__set_name__(object)
except TypeError as e:
    print("prop_set_name_err", "2 arguments" in str(e))


# 7. complex.real / complex.imag member descriptors + pow/complex kwargs.
print("complex_descr", type(complex.real).__name__, (3 + 4j).real, (3 + 4j).imag)
print("complex_kw", complex(real=2, imag=5), pow(base=2, exp=5, mod=7), pow(2, 3, None))


# 8. Metaclass inheriting from (type, ABC) and super() on descriptor subclasses.
import abc


class MetaBase(metaclass=abc.ABCMeta):
    @abc.abstractmethod
    def x(self):
        pass


class MetaSub(type, MetaBase):
    def x(self):
        return 1


class UsingMeta(metaclass=MetaSub):
    pass


class SubProp(property):
    pass


class PBase:
    @SubProp
    def val(self):
        return 99


class PSub(PBase):
    @property
    def val(self):
        return super().val + 1


print("meta_abc_and_super_subdescr", UsingMeta.__class__ is MetaSub, PSub().val)
