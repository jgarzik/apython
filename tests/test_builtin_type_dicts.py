# What the dictionaries of the builtin types hold, and how it behaves: the
# kinds inspect, pydoc and mock tell apart.
import inspect
import sys
import time
import types


def kind(tp, name):
    return type(tp.__dict__[name]).__name__


def why(fn, *args):
    try:
        return repr(fn(*args))
    except Exception as e:
        return "%s: %s" % (type(e).__name__, e)


def f(a, b=1):
    "doc"
    return a


print("-- fields and computed attributes")
for tp, names in [
    (types.CodeType, "co_name co_consts co_flags co_code co_varnames"),
    (types.FunctionType, "__closure__ __globals__ __doc__ __code__ __defaults__"),
    (types.MethodType, "__func__ __self__"),
    (types.BuiltinFunctionType, "__module__ __name__ __self__"),
    (types.FrameType, "f_trace_lines f_lineno f_back"),
    (types.TracebackType, "tb_frame tb_lasti tb_next tb_lineno"),
    (types.GenericAlias, "__args__ __origin__ __parameters__"),
    (types.ModuleType, "__dict__ __annotations__"),
    (property, "fget fset fdel __doc__ __isabstractmethod__"),
    (staticmethod, "__func__ __wrapped__ __isabstractmethod__"),
    (classmethod, "__func__ __wrapped__ __isabstractmethod__"),
    (super, "__self__ __thisclass__ __self_class__"),
    (type, "__base__ __flags__ __basicsize__ __mro__ __name__ __bases__ __doc__"),
    (BaseException, "__suppress_context__ __cause__ __context__ args"),
    (AttributeError, "name obj"),
    (ImportError, "name path"),
    (StopIteration, "value"),
    (SyntaxError, "msg lineno text"),
    (UnicodeDecodeError, "encoding object start end reason"),
    (type(sys.flags), "optimize"),
    (type(sys.version_info), "major"),
    (time.struct_time, "tm_year tm_zone"),
]:
    print(tp.__name__, *("%s=%s" % (n, kind(tp, n)) for n in names.split()))

print(inspect.ismemberdescriptor(types.CodeType.co_name),
      inspect.isgetsetdescriptor(types.CodeType.co_name),
      inspect.ismemberdescriptor(types.CodeType.co_code))

print("-- read through the descriptor")
print(types.CodeType.co_name.__get__(f.__code__), types.CodeType.co_name)
print(type.__dict__["__base__"].__get__(bool))
print(type.__dict__["__basicsize__"].__get__(int) == int.__basicsize__)
print(type(sys.version_info).major.__get__(sys.version_info))
print(types.FunctionType.__dict__["__doc__"].__get__(f))
print(StopIteration.value.__get__(StopIteration(4)), StopIteration(5).value)
print(SyntaxError.msg.__get__(SyntaxError("m")))
print(why(types.CodeType.co_name.__get__, 3))
print(types.CodeType.co_name.__objclass__, types.CodeType.co_name.__name__,
      types.CodeType.co_name.__qualname__)

print("-- stored through it")
e = StopIteration(1)
StopIteration.value.__set__(e, 2)
print(e.value)
e.value = 3
print(e.value)
f.__doc__ = "other"
print(f.__doc__)
types.FunctionType.__dict__["__doc__"].__set__(f, "third")
print(f.__doc__)
for obj, name in [(f, "__closure__"), (f, "__globals__"), (f.__code__, "co_name"),
                  (f.__code__, "co_code"), (property(f), "fget"), (bool, "__base__"),
                  (sys.version_info, "major"), (staticmethod(f), "__func__")]:
    print(name, why(setattr, obj, name, 1))
print(why(types.CodeType.co_name.__set__, f.__code__, "x"))

print("-- __new__")
for tp in (object, type, bool, int, list, dict, property, BaseException, OSError,
           types.ModuleType, types.MappingProxyType, types.SimpleNamespace):
    new = tp.__dict__["__new__"]
    print(tp.__name__, type(new).__name__, repr(new).split(" at ")[0],
          new.__self__ is tp, new.__name__, new.__qualname__ == tp.__name__ + ".__new__",
          tp.__new__ is new)
# It does not take the object it is read from.
print([].__new__(list), ValueError("x").__new__(ValueError, 1), (3).__new__(int, 7))
new = [].__new__
print(why([].__new__, 3), getattr([], "__new__") is new, object().__new__ is object.__new__)
print(why(list.__new__, int))
print(why(BaseException.__new__))
print(why(OSError.__new__, 3))
print(why(BaseException.__new__, int))


class L(list):
    def __new__(cls, *args):
        self = super().__new__(cls, *args)
        self.made = True
        return self


class M(type):
    def __new__(mcls, name, bases, ns, **kw):
        ns["kw"] = kw
        return super().__new__(mcls, name, bases, ns)


class E(KeyError):
    def __new__(cls, *args):
        self = super().__new__(cls, *args)
        self.seen = args
        return self


class C(metaclass=M, k=1):
    pass


print(L([1, 2]), L([1]).made, C.kw, E(1, 2).seen, E(1, 2).args)
print([a.kind for a in inspect.classify_class_attrs(list) if a.name == "__new__"])

print("-- docstrings")


class Seq:
    def __getitem__(self, i):
        raise IndexError


for tp in (type(sys.flags), type(sys.version_info), type(sys.hash_info),
           type(sys.float_info), type(sys.int_info), time.struct_time):
    print(tp.__name__, repr(tp.__doc__)[:60], repr(tp.__repr__.__doc__))
print(type(sys.flags).utf8_mode.__doc__, "|", type(sys.version_info).major.__doc__)
for it in (iter([]), iter(()), iter({}), iter(set()), iter(""), iter(b""),
           iter(range(0)), iter(Seq()), iter(int, 0), reversed([])):
    tp = type(it)
    print(tp.__name__, tp.__next__.__doc__, "|",
          getattr(getattr(tp, "__length_hint__", None), "__doc__", None))
