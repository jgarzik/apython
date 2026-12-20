# What a class body's namespace holds, and in which order, when the metaclass
# and the finished class see it.
class M(type):
    def __new__(m, name, bases, ns):
        print(name, list(ns))
        return super().__new__(m, name, bases, ns)


class A(metaclass=M):
    "doc"
    x: int = 1

    def m(self):
        __class__


class B(metaclass=M):
    pass


class C[T](metaclass=M):
    "doc"
    print(__type_params__, T)
    y: T


class D[T, *U](dict):
    params = __type_params__

    def get[V](self, v: V): pass


print(D.params is D.__type_params__, D.__type_params__, D.get.__type_params__)
for c in (A, B, C, D, type("Z", (), {"a": 1}),
          type("Z", (), {"__slots__": ("a", "b"), "q": 1}),
          type("Z", (), {"__slots__": ("__doc__",)})):
    print([k for k in vars(c) if k not in ("__static_attributes__", "__firstlineno__")])
print(type("Z", (), {"__slots__": ("__doc__",)}).__doc__)
try:
    type("Z", (), {"__slots__": ("__doc__",), "__doc__": "x"})
except ValueError as e:
    print(e)
ns = {}
exec("'doc'\nx: int = 1", ns)
print([k for k in ns if k != "__builtins__"])
