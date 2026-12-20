# The names a compiled function, class or alias reports, and its locals' order.
class C:
    def __f(self):
        def g(): pass
        return (g, (x for x in ()), [lambda: 1 for i in "a"][0],
                [[lambda: 1 for i in "a"] for j in "a"][0][0])
    h = __f

    class __D:
        def k(): pass
    kk = __D.k
    dd = __D
    ll = [lambda: 1 for i in "a"][0]
    mm = [(i for j in "a") for i in "a"][0]

    def p[__T](self): return __T
    type __X = int
    xx = __X


for x in C().h():
    print(x.__qualname__, x.__name__)
for x in (C.h, C.kk, C.dd, C.ll, C.mm):
    print(x.__name__, x.__qualname__)
print(C.h.__code__.co_name, C.h.__code__.co_qualname, C.xx.__name__, C().p())
type X = [lambda: 1]
print(X.__value__[0].__qualname__)


def f[T: (lambda: 1, int)](): pass


print(f.__type_params__[0].__constraints__[0].__qualname__)
print(next(lambda: (lambda: 2) for i in "a")().__qualname__)


def outer():
    global made

    def made():
        def inner(): pass
        return inner
    return made


print(outer().__qualname__, made().__qualname__)
n = 40
src = "".join(" " * i + f"def a{i}():\n" for i in range(n)) + " " * n + "return 1\n"
src += "".join(" " * i + f"return a{i}\n" for i in range(n - 1, 0, -1))
exec(src)
q = a0
for i in range(n - 1):
    q = q()
print(q.__qualname__.count("<locals>"), q.__qualname__[:30])

# locals are numbered by first use in the code, parameters first
def order(a, *b, c, **d):
    if a:
        p = 1
    else:
        q = 2
    for i in b:
        r = [z for z in b]
    only: int
    try:
        s = 3
    except E as e:
        t = 4
    else:
        u = 5
    return locals()


print(order.__code__.co_varnames, order.__code__.co_nlocals)
print(order(1, 2, c=3), order(0, c=3))


def cells(a, b):
    while (m := a):
        n = 1
        a = 0
    else:
        o = 2
    return (lambda: (m, a, o)), locals()


print(cells.__code__.co_varnames, cells.__code__.co_cellvars, cells(1, 2)[1], cells(1, 2)[0]())


def dflt(a=1, b=2, *, k=3): pass


def two(a=[], b=(lambda: 1), *, k=(lambda: 2)): return lambda: 3


ns = {}
code = compile("def f(a=(lambda: 1), *, b=lambda: 2) -> (lambda: 3): pass", "f", "exec")
print([(c.co_name, c.co_flags & 16) for c in code.co_consts if hasattr(c, "co_name")])
print(dflt.__defaults__, dflt.__kwdefaults__)


def outer(a=1, b=2):
    def f(c=3, d=4):
        pass
    return f


print([c if not hasattr(c, "co_name") else c.co_name for c in outer.__code__.co_consts])
