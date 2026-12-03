# Regression tests for builtin/method keyword and arity error messages
import collections
import itertools
import struct

class BadStr(str):
    def __str__(self):
        return "bad"

cases = [
    (int.from_bytes, (b"a", "little", False), {}, "from_bytes() takes at most 2 positional arguments (3 given)"),
    ({}.get, (), {}, "get expected at least 1 argument, got 0"),
    ({}.get, (1, 2, 3), {}, "get expected at most 2 arguments, got 3"),
    (input, (1, 2), {}, "input expected at most 1 argument, got 2"),
    ([].index, (), {"x": 2}, "list.index() takes no keyword arguments"),
    (hasattr, (), {"x": 2}, "hasattr() takes no keyword arguments"),
    (getattr, (), {"x": 2}, "getattr() takes no keyword arguments"),
    (next, (), {"x": 2}, "next() takes no keyword arguments"),
    (struct.pack, (), {"x": 2}, "_struct.pack() takes no keyword arguments"),
    (struct.pack_into, (), {"x": 2}, "_struct.pack_into() takes no keyword arguments"),
    (collections.deque().index, (), {"x": 2}, "deque.index() takes no keyword arguments"),
    (struct.Struct.pack, (struct.Struct(""),), {"x": 2}, "Struct.pack() takes no keyword arguments"),
    (staticmethod, (), {"func": id}, "staticmethod() takes no keyword arguments"),
    (classmethod, (), {"func": id}, "classmethod() takes no keyword arguments"),
    (itertools.product, (0,), {"repeat": 1, "foo": 2}, "product() takes at most 1 keyword argument (2 given)"),
    (ImportError, (0,), {"name": 1, "path": 2, "name_from": 3, "foo": 4}, "ImportError() takes at most 3 keyword arguments (4 given)"),
    (min, (0,), {"default": 1, "key": 2, "foo": 3}, "min() takes at most 2 keyword arguments (3 given)"),
    (round, (1.75,), {BadStr("foo"): 1}, "invalid keyword argument for round()"),
]

for fn, args, kw, expected in cases:
    try:
        fn(*args, **kw)
        assert False, f"expected TypeError for {fn}"
    except TypeError as e:
        assert expected in str(e), (fn, expected, str(e))

# Valid round() with keyword args still works
assert round(number=1.75, ndigits=1) == 1.8
assert round(1.75, ndigits=1) == 1.8
assert round(1.75, ndigits=None) == 2

print("OK")
