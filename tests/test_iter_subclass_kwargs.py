# Subclassing zip, map, filter, enumerate, and itertools.islice: preserving the
# subclass type, accepting extra keyword arguments when __init__ is overridden
# on types whose own constructor takes no keywords, and exposing __new__ for
# super().__new__(cls, *args).
import gc
from itertools import islice

testcases = [
    ("zip", zip, ([1, 2], "ab"), False),
    ("zip_empty", zip, (), False),
    ("filter", filter, (None, [0, 1, 2]), True),
    ("map", map, (str, [1, 2]), True),
    ("islice", islice, ([1, 2, 3, 4], 1, 3), True),
    ("enumerate", enumerate, (["a", "b"],), False),
]

for label, cls, args, init_takes_kw in testcases:
    class PlainSub(cls):
        pass

    u = PlainSub(*args)
    print(label, "plain:", type(u) is PlainSub, list(u))
    try:
        PlainSub(*args, newarg=3)
        print(label, "plain kw: no error")
    except TypeError:
        print(label, "plain kw: TypeError")

    if init_takes_kw:
        class InitSub(cls):
            def __init__(self, *a, newarg=None):
                self.newarg = newarg

        u = InitSub(*args, newarg=3)
        print(label, "init:", type(u) is InitSub, list(u), u.newarg)

    class NewSub(cls):
        def __new__(subcls, *a, newarg=None):
            self = super().__new__(subcls, *a)
            self.newarg = newarg
            return self

    u = NewSub(*args, newarg=7)
    print(label, "new:", type(u) is NewSub, list(u), u.newarg)

# zip subclass with strict=True
class StrictZip(zip):
    pass

sz = StrictZip([1, 2], [3, 4], strict=True)
print("zip strict:", type(sz) is StrictZip, list(sz))

# Subclass __init__ with wrong positional arity + kwargs reports positional count.
class InitFilter(filter):
    def __init__(self, *a, newarg=None):
        self.newarg = newarg

try:
    InitFilter(None, newarg=3)
    print("InitFilter bad arity: no error")
except TypeError as exc:
    print("InitFilter bad arity:", exc)

# Ensure subclass instances with attribute dicts release cleanly under GC.
class HolderZip(zip):
    pass

hz = HolderZip([1], [2])
hz.cycle = hz
del hz
gc.collect()
print("done")
