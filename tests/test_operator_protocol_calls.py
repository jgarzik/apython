# Which special methods an operator calls, in what order and how often, from
# the operator itself, its in-place form, and the functions that apply it.
import math
import operator

log = []


def method(cls, name, result=NotImplemented):
    def f(self, other):
        log.append(cls + "." + name)
        return result
    f.__name__ = name
    return f


def make(name, names, base=object, result=NotImplemented):
    return type(name, (base,), {n: method(name, n, result) for n in names})


def attempt(label, f):
    log.clear()
    try:
        r = f()
        r = type(r).__name__ if isinstance(r, object) and not isinstance(
            r, (int, str, list, tuple, float, bytes, set, dict)) else repr(r)
    except Exception as e:
        r = type(e).__name__ + ": " + str(e)
    print(label, log, r)


def inplace(op):
    def f(a, b):
        ns = {"a": a, "b": b}
        exec("a " + op + "= b", ns)
        return ns["a"]
    return f


OPS = {"+": ("add", operator.add, operator.iadd),
       "*": ("mul", operator.mul, operator.imul),
       "-": ("sub", operator.sub, operator.isub),
       "**": ("pow", operator.pow, operator.ipow),
       "@": ("matmul", operator.matmul, operator.imatmul),
       "|": ("or", operator.or_, operator.ior),
       ">>": ("rshift", operator.rshift, operator.irshift),
       "/": ("truediv", operator.truediv, operator.itruediv)}

for op, (nm, func, ifunc) in OPS.items():
    fwd, rev, inp = "__%s__" % nm, "__r%s__" % nm, "__i%s__" % nm
    A = make("A", [fwd, rev, inp])
    B = make("B", [fwd, rev])
    Sub = make("Sub", [fwd, rev, inp], A)
    Plain = make("Plain", [], A)
    Rev = make("Rev", [rev], result="rev")
    Only = make("Only", [inp], result="inplace")
    L = make("L", [inp, fwd], list)
    LR = make("LR", [rev], list, "lr")
    T = make("T", [fwd], tuple)
    F = make("F", [rev], float, "f")
    plain = eval("lambda a, b: a %s b" % op)
    values = [("A", A()), ("B", B()), ("Sub", Sub()), ("Plain", Plain()),
              ("Rev", Rev()), ("Only", Only()), ("L", L([1])),
              ("LR", LR([2])), ("T", T((1,))), ("F", F(1.5)), ("1", 1),
              ("1.5", 1.5), ("'s'", "s"), ("[0]", None), ("{1}", {1}),
              ("2**70", 2 ** 70), ("True", True)]
    for an, a in values:
        for bn, b in values:
            for kind, f in ((op, plain), (op + "=", inplace(op)),
                            (nm, func), ("i" + nm, ifunc)):
                left = [0] if an == "[0]" else a
                right = [0] if bn == "[0]" else b
                if an == "L":
                    left = L([1])
                elif an == "LR":
                    left = LR([2])
                elif an == "{1}":
                    left = {1}
                if op == "**" and (an == "2**70" or bn == "2**70"):
                    continue
                attempt("%s %s %s" % (an, kind, bn), lambda: f(left, right))
A = make("A", ["__add__", "__radd__", "__iadd__", "__mul__", "__rmul__"])
attempt("sum", lambda: sum([A(), A()], A()))
attempt("sum int", lambda: sum([1, A()]))
attempt("prod", lambda: math.prod([A(), 2]))
attempt("print >>", lambda: print >> 1)
attempt("rshift(print)", lambda: operator.rshift(print, 1))


# A subscript on every sort of object, and its refusals by type name.
class Container:
    __contains__ = None

    def __iter__(self):
        return iter([1])


class Old:
    def __getitem__(self, i):
        if i == 3:
            raise IndexError(i)
        return i


class Bad:
    def __getitem__(self, i):
        raise ValueError(i)


class Meta(type):
    def __getitem__(cls, i):
        return "meta", i


class WithMeta(metaclass=Meta):
    pass


class Generic:
    def __class_getitem__(cls, i):
        return cls.__name__, i


def store(a, b):
    a[b] = 0


def delete(a, b):
    del a[b]


for name, x in [("1", 1), ("1.5", 1.5), ("'abc'", "abc"), ("tuple", (1, 2)),
                ("None", None), ("int", int), ("Generic", Generic),
                ("WithMeta", WithMeta), ("Old", Old()), ("Bad", Bad()),
                ("object", object()), ("range", range(3)), ("bytes", b"ab"),
                ("function", store), ("Container", Container())]:
    for key in (1, "k", 1.5, None):
        attempt("%s[%r]" % (name, key), lambda: x[key])
        attempt("getitem(%s, %r)" % (name, key), lambda: operator.getitem(x, key))
        attempt("%s[%r] = 0" % (name, key), lambda: store(x, key))
        attempt("setitem(%s, %r)" % (name, key), lambda: operator.setitem(x, key, 0))
        attempt("del %s[%r]" % (name, key), lambda: delete(x, key))
        attempt("delitem(%s, %r)" % (name, key), lambda: operator.delitem(x, key))
        if name != "WithMeta":          # whose items never end
            attempt("%r in %s" % (key, name), lambda: key in x)
            attempt("%r not in %s" % (key, name), lambda: key not in x)
            attempt("contains(%s, %r)" % (name, key),
                    lambda: operator.contains(x, key))
