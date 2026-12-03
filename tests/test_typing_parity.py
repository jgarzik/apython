"""Parity tests for _typing, types.GenericAlias, descriptors __dict__, re final, type repr, and __slots__ dict."""
import collections.abc
import inspect
import re
import typing
import weakref


# 1. _typing._caller() returns None when __name__ is absent in exec globals
ns = {}
exec("import typing\nT = typing.TypeVar('T')\nP = typing.ParamSpec('P')\nTs = typing.TypeVarTuple('Ts')", ns)
assert ns["T"].__module__ is None
assert ns["P"].__module__ is None
assert ns["Ts"].__module__ is None

# 2. Weakrefs on TypeVar, ParamSpec, TypeVarTuple, ParamSpecArgs, ParamSpecKwargs, TypeAliasType
T = typing.TypeVar("T")
P = typing.ParamSpec("P")
Ts = typing.TypeVarTuple("Ts")
A = typing.TypeAliasType("A", int)
for obj in (T, P, Ts, P.args, P.kwargs):
    r = weakref.ref(obj)
    assert r() is obj

# 3. Cannot subclass TypeVar, ParamSpec, TypeVarTuple, re.Pattern, re.Match
for base, name in (
    (typing.TypeVar, "TypeVar"),
    (typing.ParamSpec, "ParamSpec"),
    (typing.TypeVarTuple, "TypeVarTuple"),
    (re.Pattern, "re.Pattern"),
    (re.Match, "re.Match"),
):
    try:
        type("Sub", (base,), {})
        assert False, f"expected TypeError subclassing {name}"
    except TypeError as e:
        assert "is not an acceptable base type" in str(e), str(e)

# 4. TypeVar / ParamSpec infer_variance + explicit variance -> ValueError
for cls in (typing.TypeVar, typing.ParamSpec):
    for kw in ({"covariant": True, "infer_variance": True}, {"contravariant": True, "infer_variance": True}):
        try:
            cls("X", **kw)
            assert False, f"expected ValueError for {cls} {kw}"
        except ValueError:
            pass

# 5. TypeVar bound validation
try:
    typing.TypeVar("X", bound=(1, 2))
    assert False
except TypeError as e:
    assert "Bound must be a type." in str(e), str(e)

# 6. Generic.__module__ == 'typing'
assert typing.Generic.__module__ == "typing"
assert repr(typing.Generic[T]) == "typing.Generic[~T]"

# 7. NewType.__call__ works as instance and class attr
UserId = typing.NewType("UserId", int)
assert UserId(5) == 5
class Holder:
    UserName = typing.NewType("UserName", str)
assert Holder().UserName("Joe") == "Joe"
assert typing._idfunc.__module__ == "_typing"

# 8. _CallableGenericAlias repr & error wording
assert repr(collections.abc.Callable[..., str]) == "collections.abc.Callable[..., str]"
assert repr(collections.abc.Callable[P, T]) == "collections.abc.Callable[~P, ~T]"
try:
    collections.abc.Callable[P, T][int, str, str]
    assert False
except TypeError as e:
    assert "many arguments for" in str(e), str(e)

# 9. GenericAlias.__call__ sets __orig_class__
class C1(collections.abc.Callable):
    def __call__(self):
        return None
ga = C1[[int], T]
inst = ga()
assert inst.__class__ is C1
assert inst.__orig_class__ == ga

class MyTup(typing.Tuple[T, T]):
    pass
mt = MyTup[int]()
assert mt.__class__ is MyTup
assert mt.__orig_class__ == MyTup[int]

# 10. GenericAlias ignores class objects (TypeVar, ParamSpec, TypeVarTuple, Generic subclasses)
class GenSub(typing.Generic[T]):
    pass
class FakeParams:
    __parameters__ = (T,)
for cls in (GenSub, FakeParams, typing.TypeVar, typing.ParamSpec, typing.TypeVarTuple):
    assert list[cls].__parameters__ == ()
    assert tuple[cls, T][int] == tuple[cls, int]
    try:
        list[cls][int]
        assert False
    except TypeError as e:
        assert "is not a generic class" in str(e), str(e)

# 11. type_repr uses __qualname__ for nested classes
def outer():
    class LocalSub(typing.Any):
        pass
    return LocalSub
ls = outer()
assert "outer.<locals>.LocalSub" in repr(ls), repr(ls)

# 12. __slots__ as dict
class SlottedDict(typing.Generic[T]):
    __slots__ = {"banana": 42}
sd = SlottedDict()
sd.banana = "yes"
assert sd.banana == "yes"
try:
    sd.foobar = "no"
    assert False
except AttributeError:
    pass

# 13. classmethod & staticmethod __dict__ (typing.final)
class Methods:
    @typing.final
    @classmethod
    def cm(cls):
        pass
    @typing.final
    @staticmethod
    def sm():
        pass
assert inspect.getattr_static(Methods, "cm").__final__ is True
assert inspect.getattr_static(Methods, "sm").__final__ is True

print("OK")
