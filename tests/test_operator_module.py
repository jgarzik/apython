"""_operator: the functions beside the operators, and the three getters."""
import _operator
import copy
import gc
import operator
import pickle
from operator import attrgetter, itemgetter, length_hint, methodcaller


def show(label, call):
    try:
        print(label, "->", call())
    except Exception as e:
        print(label, "->", type(e).__name__, e)


print("getters")
by_item = itemgetter(1)
print(by_item, by_item((5, 6, 7)), by_item([5, 6]), by_item({1: "one"}))
print(itemgetter(-1)((1, 2)), itemgetter(1, "a"), itemgetter(0, 2)((5, 6, 7)))
print(itemgetter(slice(1, 3))("abcd"), itemgetter(True)((1, 2)))
by_attr = attrgetter("real")
print(by_attr, by_attr(5), attrgetter("real.imag", "numerator")(7))
print(attrgetter("a.b", "c"), attrgetter("a.b"))
by_call = methodcaller("split", ",", maxsplit=1)
print(by_call, by_call("a,b,c"), methodcaller("upper")("x"))
print(methodcaller("f", 1, 2))
for tp in itemgetter, attrgetter, methodcaller:
    print(tp, tp.__module__, tp.__qualname__, tp.__text_signature__)
    print(sorted(set(vars(tp)) - {"__vectorcalloffset__"}))
    print(tp.__doc__)

print("pickled and copied")
for getter in (by_item, by_attr, by_call, itemgetter(1, 2),
               attrgetter("a.b", "c"), methodcaller("upper"),
               methodcaller("f", 1, [2])):
    print(getter.__reduce__())
    for protocol in range(pickle.HIGHEST_PROTOCOL + 1):
        print(repr(pickle.loads(pickle.dumps(getter, protocol))), end=" ")
    print(copy.copy(getter), copy.deepcopy(getter))

print("inside themselves")
for make in (itemgetter, lambda x: methodcaller("f", x, k=x),
             lambda x: itemgetter(x, 1)):
    cell = []
    cell.append(make(cell))
    print(cell[0])
    del cell
print(gc.is_tracked(by_item), isinstance(gc.collect(), int))


class Broken:
    def __repr__(self):
        raise ValueError("repr")

    def __getitem__(self, i):
        raise ValueError("item %r" % (i,))

    @property
    def p(self):
        raise ValueError("property")


show("repr item", lambda: repr(itemgetter(Broken())))
show("repr call", lambda: repr(methodcaller("f", Broken())))
show("repr keyword", lambda: repr(methodcaller("f", a=Broken())))
show("get item", lambda: itemgetter(1)(Broken()))
show("get items", lambda: itemgetter(1, 2)(Broken()))
show("get attribute", lambda: attrgetter("p")(Broken()))
show("get attributes", lambda: attrgetter("__class__", "p")(Broken()))

print("refused")
show("no attribute", lambda: attrgetter())
show("not a name", lambda: attrgetter("a", 1))
show("no item", lambda: itemgetter())
show("keyword", lambda: itemgetter(a=1))
show("no method", lambda: methodcaller())
show("only keywords", lambda: methodcaller(a=1))
show("not a method's name", lambda: methodcaller(1))
for getter in by_item, by_attr, by_call:
    show("called with none", lambda: getter())
    show("called with two", lambda: getter(1, 2))
    show("called with a keyword", lambda: getter(a=1))
    show("set on it", lambda: setattr(getter, "x", 1))
show("base", lambda: type("X", (itemgetter,), {}))
show("set on the type", lambda: setattr(itemgetter, "x", 1))
show("out of range", lambda: itemgetter(5)((1,)))
show("missing", lambda: attrgetter("real.b")(1))
show("empty", lambda: attrgetter("")(1))
show("a dot", lambda: attrgetter(".")(1))
show("missing method", lambda: methodcaller("a", b=1)(3))
show("__call__", lambda: by_item.__call__((1, 2)))
show("__new__", lambda: itemgetter.__new__(int, 1))
show("__reduce__", lambda: itemgetter.__reduce__(3))

print("unary")


class Plain:
    pass


for name in "neg", "pos", "inv", "invert", "abs", "not_", "truth", "index":
    for x in 5, -3, 1.5, 2**80, 1j, "s", [], None, Plain():
        if not (name in ("inv", "invert") and x is True):
            show(name + " " + type(x).__name__,
                 lambda: getattr(operator, name)(x))
show("- in place", lambda: -"x")
show("+ in place", lambda: +Plain())
show("~ in place", lambda: ~1.5)

print("sequences")
for a, b in (([1], [2]), ((1,), (2,)), ("a", "b"), ([1], (2,)), (1, 2),
             ([1], 2), ({1: 1}, {2: 2}), (b"a", bytearray(b"b")),
             (None, [1]), (Plain(), Plain())):
    show("concat", lambda: operator.concat(a, b))
    show("iconcat", lambda: operator.iconcat(a, b))
show("countOf", lambda: operator.countOf([1, 1.0, True, 2], 1))
show("indexOf", lambda: operator.indexOf("abc", "c"))
show("indexOf", lambda: operator.indexOf([1], 2))
show("contains", lambda: operator.contains(3, 2))
show("setitem", lambda: operator.setitem([1], 0, 2))
show("delitem", lambda: operator.delitem({1: 1}, 2))
show("is_", lambda: (operator.is_(None, None), operator.is_not(1, "1")))
show("call", lambda: operator.call(dict, [(1, 2)], a=1))
show("call", lambda: operator.call())

print("length_hint")


class Hint:
    def __init__(self, hint):
        self.hint = hint

    def __length_hint__(self):
        return self.hint


show("list", lambda: (length_hint([1, 2]), length_hint(iter([1]), 9)))
show("none", lambda: (length_hint(3), length_hint(3, 7), length_hint(3, -7)))
for hint in 3, -1, 2**70, -2**70, "x", NotImplemented, True:
    show(hint, lambda: length_hint(Hint(hint), 4))
show("list of a hint too large", lambda: list(Hint(2**70)))
show("a default that is no integer", lambda: length_hint([], 1.5))
show("a default too large", lambda: length_hint(1, 2**70))

print("arguments")
for name in "add", "truth", "setitem", "length_hint", "_compare_digest":
    f = getattr(_operator, name)
    show(name, lambda: f())
    show(name, lambda: f(1, 2, 3, 4))
    show(name, lambda: f(a=1))

print("_compare_digest")
for a, b in (("a", "a"), ("a", "b"), ("a", "\xe9"), ("a", b"a"), (b"a", "a"),
             (b"a", 1), (1, b"a"), (1, 2), (b"ab", bytearray(b"ab")),
             (b"", b"a"), (b"a", b""), (b"aa", b"a"), ("", ""),
             (memoryview(b"x"), b"x"),
             (memoryview(b"abcd").cast("B", (2, 2)), b"abcd"),
             (b"abcd", memoryview(b"abcd").cast("B", (2, 2)))):
    show((type(a).__name__, type(b).__name__),
         lambda: _operator._compare_digest(a, b))

print(sorted(dir(_operator)))
print(_operator.__doc__)

print("__index__")


class SubInt(int):
    pass


class Index:
    def __init__(self, value):
        self.value = value

    def __index__(self):
        return self.value


class Seq:
    def __getitem__(self, i):
        return i

    def __add__(self, other):
        return "added"

    def __iadd__(self, other):
        return "added in place"


import warnings
with warnings.catch_warnings(record=True) as seen:
    warnings.simplefilter("always")
    for value in 2, SubInt(2), True, 2**70, SubInt(2**70), 1.5, "s":
        show("index", lambda: (operator.index(Index(value)),
                               type(operator.index(Index(value)))))
        show("subscript", lambda: "abcd"[Index(value)])
        show("slice", lambda: "abcd"[:Index(value)])
        show("repeat", lambda: len((1,) * Index(value)))
    for w in seen:
        print(w.category.__name__, w.message)
with warnings.catch_warnings():
    warnings.simplefilter("error")
    show("as an error", lambda: operator.index(Index(SubInt(2))))
    show("as an error", lambda: "abcd"[Index(True)])
show("concat a class", lambda: operator.concat(Seq(), Seq()))
show("iconcat a class", lambda: operator.iconcat(Seq(), Seq()))
show("concat a class to a list", lambda: operator.concat([1], Seq()))


class HintRaises:
    def __init__(self, exc):
        self.exc = exc

    def __length_hint__(self):
        raise self.exc


show("a hint's TypeError", lambda: length_hint(HintRaises(TypeError), 12))
show("a hint's ValueError", lambda: length_hint(HintRaises(ValueError), 12))
with warnings.catch_warnings(record=True) as seen:
    warnings.simplefilter("always")
    import cmath
    import math
    for value in 2, SubInt(2), True, 2**70, 1.5, "s":
        for use in (float, complex, math.sqrt, cmath.sqrt, bytes, range, hex,
                    lambda x: next(enumerate("a", x)), "x".__mul__,
                    [1].__mul__, bytearray(b"a").__mul__, "abc".center):
            show(type(value).__name__, lambda: use(Index(value)))
    for w in seen:
        print(w.category.__name__, w.message)

print("bases")
for value in (0, 1, -1, 7, 8, 255, -256, 2**50 - 1, 2**50, -2**50, -2**50 - 1,
              2**63, -2**63, 2**64 - 1, 2**200 + 5, -2**200, True, SubInt(9)):
    print(hex(value), oct(value), bin(value))
for f in hex, oct, bin:
    show(f.__name__, lambda: f(1.5))
    show(f.__name__, lambda: f("1"))
    show(f.__name__, lambda: f())
    show(f.__name__, lambda: f(1, 2))
