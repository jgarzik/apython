# weakref.ProxyType and weakref.CallableProxyType must expose all CPython 3.12
# dunder slot wrappers in tp_dict and dispatch them cleanly.

import weakref

EXPECTED_PROXY_DUNDERS = [
    "__abs__", "__add__", "__and__", "__bool__", "__bytes__", "__contains__",
    "__delattr__", "__delitem__", "__divmod__", "__doc__", "__eq__",
    "__float__", "__floordiv__", "__ge__", "__getattribute__", "__getitem__",
    "__gt__", "__hash__", "__iadd__", "__iand__", "__ifloordiv__",
    "__ilshift__", "__imatmul__", "__imod__", "__imul__", "__index__",
    "__int__", "__invert__", "__ior__", "__ipow__", "__irshift__", "__isub__",
    "__iter__", "__itruediv__", "__ixor__", "__le__", "__len__", "__lshift__",
    "__lt__", "__matmul__", "__mod__", "__mul__", "__ne__", "__neg__",
    "__next__", "__or__", "__pos__", "__pow__", "__radd__", "__rand__",
    "__rdivmod__", "__repr__", "__reversed__", "__rfloordiv__", "__rlshift__",
    "__rmatmul__", "__rmod__", "__rmul__", "__ror__", "__rpow__",
    "__rrshift__", "__rshift__", "__rsub__", "__rtruediv__", "__rxor__",
    "__setattr__", "__setitem__", "__str__", "__sub__", "__truediv__",
    "__xor__",
]

EXPECTED_CALLABLE_PROXY_DUNDERS = [
    n for n in EXPECTED_PROXY_DUNDERS if n not in ("__bytes__", "__reversed__")
] + ["__call__"]

p_missing = [n for n in EXPECTED_PROXY_DUNDERS if n not in weakref.ProxyType.__dict__]
cp_missing = [n for n in EXPECTED_CALLABLE_PROXY_DUNDERS if n not in weakref.CallableProxyType.__dict__]
print("proxy missing:", p_missing)
print("callableproxy missing:", cp_missing)
assert "__call__" not in weakref.ProxyType.__dict__


class Box:
    def __init__(self, v):
        self.v = v
        self.items = [v, v + 1]

    def __str__(self):
        return f"BoxStr({self.v})"

    def __repr__(self):
        return f"BoxRepr({self.v})"

    def __add__(self, o): return self.v + o
    def __radd__(self, o): return o + self.v
    def __sub__(self, o): return self.v - o
    def __rsub__(self, o): return o - self.v
    def __mul__(self, o): return self.v * o
    def __iadd__(self, o): self.v += o; return self
    def __neg__(self): return -self.v
    def __pos__(self): return +self.v
    def __abs__(self): return abs(self.v)
    def __invert__(self): return ~self.v
    def __bool__(self): return bool(self.v)
    def __int__(self): return int(self.v)
    def __float__(self): return float(self.v)
    def __len__(self): return len(self.items)
    def __contains__(self, x): return x in self.items
    def __getitem__(self, i): return self.items[i]
    def __setitem__(self, i, val): self.items[i] = val
    def __delitem__(self, i): del self.items[i]
    def __eq__(self, o): return self.v == o
    def __lt__(self, o): return self.v < o
    def __gt__(self, o): return self.v > o
    def __iter__(self): return iter(self.items)


class CallBox(Box):
    def __call__(self, x, y=1):
        return self.v + x + y


b = Box(10)
p = weakref.proxy(b)
PT = weakref.ProxyType
print("str:", str(p), PT.__str__(p))
print("arith:", PT.__add__(p, 5), PT.__radd__(p, 3), PT.__sub__(p, 2), PT.__rsub__(p, 20), PT.__mul__(p, 3))
print("unary:", PT.__neg__(p), PT.__pos__(p), PT.__abs__(p), PT.__invert__(p), PT.__bool__(p), PT.__int__(p), PT.__float__(p))
print("cmp:", PT.__eq__(p, 10), PT.__ne__(p, 10), PT.__lt__(p, 20), PT.__gt__(p, 20))
print("seq:", PT.__len__(p), PT.__contains__(p, 10), PT.__getitem__(p, 1))
PT.__setitem__(p, 1, 99)
print("after setitem:", b.items)
PT.__delitem__(p, 1)
print("after delitem:", b.items)
PT.__iadd__(p, 5)
print("after iadd:", b.v)
PT.__setattr__(p, "extra", 77)
print("getattr:", PT.__getattribute__(p, "extra"))
PT.__delattr__(p, "extra")
print("after delattr:", hasattr(b, "extra"))

class IterObj:
    def __init__(self, vals):
        self._it = iter(vals)

    def __iter__(self):
        return self

    def __next__(self):
        return next(self._it)


it_obj = IterObj([100, 200])
pit = weakref.proxy(it_obj)
print("iter/next:", PT.__next__(pit), PT.__next__(pit))

cb = CallBox(10)
cp = weakref.proxy(cb)
print("call:", weakref.CallableProxyType.__call__(cp, 5, y=2))
