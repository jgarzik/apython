"""A built-in type's own descriptors do not hide what `type` says about it."""
import pickle
import types

TYPES = [types.FunctionType, types.BuiltinFunctionType, types.MethodType,
         types.GeneratorType, types.CodeType, types.FrameType, types.ModuleType,
         types.MethodDescriptorType, types.WrapperDescriptorType,
         types.ClassMethodDescriptorType, types.GetSetDescriptorType,
         types.MemberDescriptorType, types.MethodWrapperType, types.CellType,
         types.TracebackType, types.MappingProxyType, property, classmethod,
         staticmethod, super, type, int, object]

for t in TYPES:
    print(t.__name__, t.__module__, type(t.__doc__).__name__,
          type(t.__text_signature__).__name__)
    try:
        print("   ", type(t.__annotations__))
    except AttributeError as e:
        print("   ", e)


class Meta(type):
    pass


class C(metaclass=Meta):
    """doc"""
    x: int


print(C.__doc__, C.__module__, C.__annotations__, C.__text_signature__)
print(property(lambda self: 1, doc="d").__doc__, (lambda: 0).__module__)

ITERATORS = [iter([]), iter(()), iter({}), iter({}.items()), iter({}.values()),
             iter(b""), iter(bytearray()), iter(set()), iter(range(1)),
             iter(int, 1), reversed([]), {}.keys(), {}.items(), {}.values()]
known = object.__subclasses__()
print([t.__name__ for t in TYPES if t is not object and t not in known])
print([type(v).__name__ for v in ITERATORS if type(v) not in known])
print([t.__name__ for t in (type(None), type(NotImplemented), type(...), types.CoroutineType,
                            types.AsyncGeneratorType, types.GenericAlias, types.UnionType,
                            types.SimpleNamespace) if t not in known])
print(len(known) == len(set(known)))
print(all(t.__base__ is object for t in known if not t.__flags__ & (1 << 9)))


class Slots:
    __slots__ = ("a",)


for d in (Slots.__dict__["a"], types.FunctionType.__dict__["__globals__"],
          type.__dict__["__mro__"]):
    for n in ("__name__", "__qualname__", "__objclass__", "__doc__"):
        print(n, repr(getattr(d, n))[:60], type(type(d).__dict__[n]).__name__)
print(Slots.__dict__["a"].__reduce__())
print(pickle.loads(pickle.dumps(slice.__dict__["start"])) is slice.__dict__["start"])
for change in (lambda f: setattr(f, "__globals__", {}), lambda f: delattr(f, "__globals__")):
    try:
        change(lambda: 0)
    except AttributeError as e:
        print(e)
print(repr(types.FunctionType.__dict__["__globals__"]))
