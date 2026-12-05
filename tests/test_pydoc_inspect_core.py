import inspect
import pydoc
import types


# 1. DynamicClassAttribute + metaclass __getattr__
class Meta(type):
    def __getattr__(cls, name):
        if name == 'eggs':
            return 'scrambled'
        return super().__getattr__(name)


class A(metaclass=Meta):
    @types.DynamicClassAttribute
    def eggs(self):
        return 'spam'


assert A.eggs == 'scrambled', repr(A.eggs)
assert getattr(A, 'eggs') == 'scrambled'
assert A().eggs == 'spam'
assert ('eggs', 'scrambled') in inspect.getmembers(A)
assert ('eggs', 'spam') in inspect.getmembers(A())
assert inspect.Attribute('eggs', 'data', Meta, 'scrambled') in inspect.classify_class_attrs(A)
assert inspect.Attribute('eggs', 'data', A, A.__dict__['eggs']) in inspect.classify_class_attrs(A)


# 2. object.__dict__['__class__'] getset descriptor + pydoc.allmethods
assert '__class__' in object.__dict__
assert object.__dict__['__class__'].__doc__ == "the object's class"
assert object.__dict__['__class__'].__get__(42, int) is int
assert A.__class__ is Meta
assert object.__class__ is type
assert type.__class__ is type


class FakeStr(str):
    __class__ = types.SimpleNamespace


assert FakeStr().__class__ is types.SimpleNamespace
assert FakeStr.__class__ is type

class Sample:
    def method_true(self):
        return True

expected = dict(vars(object))
expected['method_true'] = Sample.method_true
del expected['__doc__']
del expected['__class__']
expected['__subclasshook__'] = Sample.__subclasshook__
expected['__init_subclass__'] = Sample.__init_subclass__
assert pydoc.allmethods(Sample) == expected


# 3. Heaptype __dict__ and __weakref__ getset descriptor __doc__
assert Sample.__dict__['__dict__'].__doc__ == 'dictionary for instance variables'
assert Sample.__dict__['__weakref__'].__doc__ == 'list of weak references to the object'


# 4. Static builtin subclasses in type.__subclasses__()
arith_subs = set(ArithmeticError.__subclasses__())
assert {FloatingPointError, OverflowError, ZeroDivisionError}.issubset(arith_subs), arith_subs
exc_subs = set(Exception.__subclasses__())
assert {ArithmeticError, AssertionError, AttributeError, LookupError, TypeError, ValueError}.issubset(exc_subs)
assert bool in int.__subclasses__()
# No duplicate entries (e.g., from IOError/EnvironmentError aliases for OSError)
assert len(Exception.__subclasses__()) == len(set(Exception.__subclasses__()))


# 5. types.UnionType __module__ and pydoc
u = int | str
assert u.__module__ == 'types'
udoc = pydoc.render_doc(u, renderer=pydoc.plaintext)
assert 'UnionType in module types object' in udoc, udoc


# 6. types.GenericAlias object.__getattribute__(..., '__doc__') and pydoc
g = list[int]
assert types.GenericAlias.__doc__ is not None
assert object.__getattribute__(g, '__doc__') == types.GenericAlias.__doc__
assert g.__doc__ == list.__doc__
assert (1).__doc__ == int.__doc__
gdoc = pydoc.render_doc(g, renderer=pydoc.plaintext)
assert 'GenericAlias in module builtins' in gdoc
assert '\nclass list(object)' in gdoc, gdoc

print("ok")
