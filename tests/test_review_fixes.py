# Regression tests for bugs caught during fresh-eyes code review.
from __future__ import annotations

import abc
import ast
import types


# 1. Long conflicting MRO base names must not overflow stack buffer
_long_bases = []
for i in range(12):
    _long_bases.append(type(f"VeryLongConflictingBaseClassNameNumber_{i:02d}_" + "X" * 35, (), {}))
A_long = type("CombinedA_" + "A" * 40, (_long_bases[0], _long_bases[1]), {})
B_long = type("CombinedB_" + "B" * 40, (_long_bases[1], _long_bases[0]), {})
try:
    type("BadMRO", (A_long, B_long), {})
    print("mro_long", "NO_EXC")
except TypeError as e:
    print("mro_long", "TypeError", "Cannot create a consistent" in str(e))


# 2. Immediate Values returned from duck-typed send / mappingproxy methods must not SIGSEGV
class BadSend:
    def __iter__(self):
        return self
    def __next__(self):
        return 1
    send = 42


def delegator():
    yield from BadSend()


g = delegator()
print("duck_send_next", next(g))
try:
    g.send(99)
    print("duck_send_int", "NO_EXC")
except TypeError:
    print("duck_send_int", "TypeError")


class BadMap:
    keys = 42
    get = 42
    def __getitem__(self, k):
        return k


mp = types.MappingProxyType(BadMap())
for meth_name, call in [("keys", lambda: mp.keys()), ("get", lambda: mp.get("a"))]:
    try:
        call()
        print(f"mp_bad_{meth_name}", "NO_EXC")
    except TypeError:
        print(f"mp_bad_{meth_name}", "TypeError")


# 3. Direct type_getattr callers with metaclass __getattr__ raising AttributeError
class MetaGA(abc.ABCMeta):
    def __getattr__(cls, name):
        raise AttributeError(name)


class AbsBase(metaclass=MetaGA):
    @abc.abstractmethod
    def foo(self):
        pass


class ConcreteSub(AbsBase):
    def foo(self):
        return 7


c = ConcreteSub()
print("abc_meta_ga", c.foo(), issubclass(ConcreteSub, AbsBase), "ConcreteSub object at" in repr(c))


# 4. classmethod_descriptor.__get__ rejects kwargs and leaves no dangling kw_names_pending
def plain_fn(a, b=2):
    return (a, b)


try:
    dict.__dict__["fromkeys"].__get__(None, x=dict)
    print("cmd_get_kw", "NO_EXC")
except TypeError:
    print("cmd_get_kw", "TypeError")
print("after_cmd_get_kw", plain_fn(10))


# 5. Custom __new__ descriptor returning an immediate when called with kwargs
class IntDescr:
    def __get__(self, obj, owner=None):
        return 42


class BadNewCls:
    __new__ = IntDescr()


try:
    BadNewCls(x=1)
    print("bad_new_kw", "NO_EXC")
except TypeError:
    print("bad_new_kw", "TypeError")
print("after_bad_new_kw", plain_fn(20))


# 6. PEP 695 nonlocal targeting shadowing type parameter must raise SyntaxError
for idx, src in enumerate([
    """
def outer():
    T = 1
    def mid[T]():
        def inner():
            nonlocal T
            T = 2
        inner()
        return T
    return mid(), T
""",
    """
def outer():
    T = 1
    class C[T]:
        nonlocal T
""",
]):
    try:
        compile(src, "<test>", "exec")
        print(f"nonlocal_tp_{idx}", "NO_EXC")
    except SyntaxError:
        print(f"nonlocal_tp_{idx}", "SyntaxError")


# 7. PEP 563 annotation unparser: {**(a or b)}, yield/yield from, lambda *args/**kw
class AnnCases:
    d: {**(a or b)}
    y1: lambda: (yield a + b)
    y2: lambda: (yield from a + b)
    l1: lambda *args: 1
    l2: lambda *, x=1: x
    l3: lambda **kw: kw
    l4: lambda a, *args: a


for k in ("d", "y1", "y2", "l1", "l2", "l3", "l4"):
    s = AnnCases.__annotations__[k]
    ast.parse(s, mode="eval")
    print(f"ann_{k}", repr(s))


# 8. Reserved-looking dunder type parameters inside a class (__class__, etc.)
# (Note: __classdict__ as a type parameter was disallowed in CPython 3.12.10+
# via gh-128632, while __class__/__classcell__/__classdictcell__ remain valid.)
class HasDunderTP:
    def m[__class__](self):
        return __class__.__name__

    class Inner1[__classcell__]:
        pass

    class Inner2[__classdictcell__]:
        pass


print(
    "tp_dunder",
    HasDunderTP().m(),
    HasDunderTP.Inner1.__type_params__[0].__name__,
    HasDunderTP.Inner2.__type_params__[0].__name__,
)


# 9. Lambda in generic class base shadowing private type parameter
def make_base(fn):
    class Base:
        _fn = staticmethod(fn)
    return Base


class Foo[__T](make_base(lambda __T=99: __T)):
    pass


print("lambda_shadow_priv_tp", Foo._fn())
