# Built-in types that compare by value and cannot change places with a key.
import array
import collections
import functools
import io
import pickle
import types

od = collections.OrderedDict(a=1)
d = {1: 1}
for v in (d.keys(), d.items(), od.keys(), od.items(), types.SimpleNamespace(), types.CellType(1),
          array.array("i"), collections.deque(), functools.cmp_to_key(int)(1),
          pickle.Pickler(io.BytesIO()).memo, pickle.Unpickler(io.BytesIO()).memo,
          [], {}, set(), bytearray(), slice, d.values()):
    T = type(v)
    print(T.__name__, T.__hash__ is None, end=" ")
    for f in (lambda: hash(v), lambda: {}.get(v), lambda: v in {}, lambda: (v, 1) in {}.items()):
        try:
            r = f()
            r = r if type(r) is bool or r is None else "a hash"
        except TypeError as e:
            r = e
        print(r, end="; ")
    print()


def t(f):
    try:
        print(f())
    except Exception as e:
        print(type(e).__name__, e)


class NS(types.SimpleNamespace):
    pass


n, m = types.SimpleNamespace(a=1), NS(a=2)
t(lambda: n < m)
t(lambda: n >= m)
t(lambda: n < 1)
t(lambda: n.__lt__(1))
t(lambda: n == m)
t(lambda: n != NS(a=1))

K = functools.cmp_to_key(lambda a, b: a - b)
t(lambda: K(1) < K(2))
t(lambda: K(1) == 1)
t(lambda: K(1) == {})
t(lambda: K(1) < K)

b = bytearray(b"ab")


def add(b, v):
    b += v
    return b


t(lambda: add(b, b))
t(lambda: add(b, memoryview(b)))
t(lambda: add(b, bytes(b)))
e = bytearray()
t(lambda: add(e, e))
