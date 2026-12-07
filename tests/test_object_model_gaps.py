"""Core object-model conformance: __call__ kwargs, richcompare order, super() descriptors, metaclass swap."""

# 1. __call__ wrapper keyword arguments
def f(a, b=10):
    return (a, b)

print("func.__call__:", f.__call__(a=42), f.__call__(1, b=2))

class Box:
    def __init__(self, x=0):
        self.x = x
    def m(self, a, b=20):
        return (self.x, a, b)
    @staticmethod
    def sm(a, b=30):
        return (a, b)

box = Box(5)
print("method.__call__:", box.m.__call__(a=7, b=8))
print("staticmethod.__call__:", Box.__dict__["sm"].__call__(a=9))
print("type.__call__:", Box.__call__(x=11).x)
print("builtin.__call__:", sorted.__call__([3, 1, 2], reverse=True))
print("method_descr.__call__:", dict.get.__call__({"a": 1}, "a"))
print("method_wrapper.__call__:", f.__call__.__call__(a=99))

# 2. Rich-comparison subclass-first does not invoke right's method twice
calls = []

class Base:
    def __eq__(self, other):
        calls.append("Base.__eq__")
        return NotImplemented

class Derived(Base):
    def __ne__(self, other):
        calls.append("Derived.__ne__")
        return NotImplemented

res = (Base() != Derived())
print("ne_low_priority:", res, calls)

calls2 = []

class B:
    def __eq__(self, other):
        calls2.append("B.__eq__")
        return NotImplemented

class C(B):
    def __eq__(self, other):
        calls2.append("C.__eq__")
        return NotImplemented

res2 = (B() == C())
print("comparison_orders:", res2, calls2)

# 3. super().d() method-mode custom descriptor & property
d_calls = []

class Descr:
    def __get__(self, inst, owner):
        d_calls.append((type(inst).__name__ if inst is not None else None, owner.__name__))
        return lambda x: x + 1

class Parent:
    d = Descr()
    @property
    def p(self):
        return lambda y: y * 2

class Child(Parent):
    def call_d(self):
        return super().d(10)
    def call_p(self):
        return super().p(7)
    @classmethod
    def call_cls_d(cls):
        return super().d(20)

ch = Child()
print("super().d() 1:", ch.call_d(), d_calls)
d_calls.clear()
print("super().d() 2:", ch.call_d(), d_calls)
print("super().p():", ch.call_p())
d_calls.clear()
print("cls super().d():", Child.call_cls_d(), d_calls)

# 4. Metaclass swap via Class.__class__ = NewMetaclass (warm inline caches)
class OldMeta(type):
    @property
    def attr(self):
        return "old"
    @property
    def meth(self):
        return lambda: "old-m"

class NewMeta(type):
    @property
    def attr(self):
        return "new"
    @property
    def meth(self):
        return lambda: "new-m"

class Target(metaclass=OldMeta):
    pass

def read_attr():
    return Target.attr

def call_meth():
    return Target.meth()

for _ in range(30):
    assert read_attr() == "old"
    assert call_meth() == "old-m"

Target.__class__ = NewMeta
print("after swap type:", type(Target).__name__)
for _ in range(30):
    assert read_attr() == "new"
    assert call_meth() == "new-m"
print("after swap warm:", read_attr(), call_meth())
