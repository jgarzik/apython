# Regression tests for PEP 695 annotation scopes, class-scope resolution,
# selective type-parameter mangling, nonlocal/syntax restrictions, and defaults.

import typing

# 1. Generic function defaults are evaluated in the enclosing scope (outside T)
try:
    exec("def f[A](x=list[A]()): pass", {})
except NameError as e:
    print("default_outside_tp:", type(e).__name__)

def with_defaults[T](a: T = "a", *, b: T = "b") -> T:
    return a + b
print("with_defaults:", with_defaults(), with_defaults.__type_params__[0].__name__)

# 2. super() inside generic method
class Base:
    def meth(self):
        return "base"

class Child(Base):
    def meth[T](self, arg: int) -> T:
        return super().meth() + "child"

print("super_generic:", Child().meth(1))

# 3. Class-scope resolution: bound, modified_later, class_deref, explicit global,
#    binding_uses_global, nested_free
class C[T]:
    T = "class"
    type Alias = T
print("class_deref:", C.Alias.__value__)

class Mod:
    T = int
    def foo[U: T](self):
        pass
    type Alias = T
Mod.T = float
print("modified_later:", Mod.foo.__type_params__[0].__bound__ is float, Mod.Alias.__value__ is float)

ns = {}
exec("""
x = "global"
def outer():
    x = "nonlocal"
    class Cls:
        type Alias = x
        val = Alias.__value__
        def meth[T: x](self, arg: x): ...
        bound = meth.__type_params__[0].__bound__
        ann = meth.__annotations__["arg"]
        x = "class"
    return Cls
""", ns)
cls = ns["outer"]()
print("binding_uses_global:", cls.val, cls.bound, cls.ann)

ns2 = {}
exec("""
x = "global"
def outer():
    x = "nonlocal"
    class Cls:
        global x
        type Alias = x
    Cls.x = "class"
    return Cls
""", ns2)
print("explicit_global:", ns2["outer"]().Alias.__value__)

ns3 = {}
exec("""
def f():
    T = str
    class C:
        T = int
        class D[U](T):
            x = T
    return C
""", ns3)
C3 = ns3["f"]()
print("nested_free:", int in C3.D.__bases__, C3.D.x is str)

# 4. Private mangling of class type parameters (unmangled __name__, mangled binding)
def make_base(arg):
    class B:
        __arg__ = arg
    return B

class Foo[__T, __U: __T](make_base(__T), make_base(lambda: __T)):
    param = __T

T_p, U_p = Foo.__type_params__
print("mangled_tp:", T_p.__name__, U_p.__name__, U_p.__bound__ is T_p, Foo.param is T_p,
      Foo.__bases__[0].__arg__ is T_p, Foo.__bases__[1].__arg__() is T_p)

# 5. Syntax restrictions
for src in [
    "def f[**A, A](): pass",
    "def f[*A: int](): pass",
    "def f[**A: (int, str)](): pass",
    "type X = (yield)",
    "type X = (y := 3)",
    "type X = [(y := 3) for _ in (1,)]",
    "class Cls[T]:\n    nonlocal T",
    "def outer[T]():\n    def inner():\n        nonlocal T",
    "class C[T]:\n    type A = lambda: T",
    "class C[T]:\n    class Inner[U]([T for _ in (1,)]): pass",
]:
    try:
        compile(src, "<test>", "exec")
        print("UNEXPECTED_OK:", src)
    except SyntaxError:
        print("SYNTAX_ERR_OK")
