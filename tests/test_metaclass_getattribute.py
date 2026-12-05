# Regression tests for metaclass __getattribute__ / __getattr__ dispatch,
# direct type slot descriptors (type.__dict__['__dict__'] / ['__mro__']),
# typing.io / typing.re deprecation warnings, and ParamSpecArgs/Kwargs guards.

import inspect
import typing
import warnings


class TrackedMeta(type):
    log = []

    def __getattribute__(cls, name):
        TrackedMeta.log.append(name)
        if name == "virtual":
            return 42
        if name == "blocked":
            raise AttributeError("blocked")
        return super().__getattribute__(name)

    def __getattr__(cls, name):
        if name == "blocked":
            return "from_getattr"
        raise AttributeError(name)


class Tracked(metaclass=TrackedMeta):
    real = 7


print("real:", Tracked.real)
print("virtual:", Tracked.virtual)
print("blocked:", Tracked.blocked)
print("getattr real:", getattr(Tracked, "real"))
try:
    _ = Tracked.missing
except AttributeError:
    print("missing: AttributeError")
print("log_len > 0:", len(TrackedMeta.log) > 0)


# Metaclass overriding __dict__ or __mro__ as properties must not fool
# type.__dict__['__dict__'].__get__(cls) or inspect.getattr_static().
class PropDictMeta(type):
    @property
    def __dict__(cls):
        return "not a dict"


class PropDictCls(metaclass=PropDictMeta):
    x = 99


class PropMroMeta(type):
    @property
    def __mro__(cls):
        return "not an mro"


class PropMroCls(metaclass=PropMroMeta):
    y = 88


print("static dict-prop:", inspect.getattr_static(PropDictCls, "x", "absent"))
print("static mro-prop y:", inspect.getattr_static(PropMroCls, "y"))
print("raw dict has x:", "x" in type.__dict__["__dict__"].__get__(PropDictCls))
print("raw mro first:", type.__dict__["__mro__"].__get__(PropMroCls)[0] is PropMroCls)


# typing.io / typing.re metaclass __getattribute__ emits DeprecationWarning
with warnings.catch_warnings(record=True) as w:
    warnings.simplefilter("always", DeprecationWarning)
    _ = typing.re.Match
    print("re.Match warn:", len(w), issubclass(w[0].category, DeprecationWarning))

with warnings.catch_warnings(record=True) as w:
    warnings.simplefilter("always", DeprecationWarning)
    from typing.io import IO
    print("from typing.io warn:", len(w) >= 1, IO is typing.IO)


# ParamSpecArgs / ParamSpecKwargs instances cannot be subclassed
P = typing.ParamSpec("P")
for base in (P.args, P.kwargs):
    try:
        class Sub(base):
            pass
    except TypeError as e:
        print(type(e).__name__, str(e))
