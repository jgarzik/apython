# collections.deque: every operation against a list model, the messages, and
# what iterators and comparisons do when the deque changes under them.
import copy
import gc
import pickle
import random
import weakref
from collections import deque


def show(f):
    try:
        r = f()
        print(type(r).__name__, repr(r) if not hasattr(r, "__next__") else "")
    except Exception as e:
        print(type(e).__name__, e)


class Model:
    """A list that behaves as a deque does."""
    def __init__(self, maxlen):
        self.v = []
        self.m = maxlen

    def right(self, x):
        self.v.append(x)
        if self.m is not None and len(self.v) > self.m:
            del self.v[0]

    def left(self, x):
        self.v.insert(0, x)
        if self.m is not None and len(self.v) > self.m:
            del self.v[-1]


def fuzz(seed):
    rnd = random.Random(seed)
    maxlen = rnd.choice([None, None, 0, 1, 3, 8, 13])
    d = deque(maxlen=maxlen)
    m = Model(maxlen)
    for step in range(300):
        op = rnd.randrange(17)
        x = rnd.choice([step, float(step), str(step), (step,), None])
        n = len(m.v)
        if op in (0, 1):
            d.append(x); m.right(x)
        elif op in (2, 3):
            d.appendleft(x); m.left(x)
        elif op == 4 and n:
            assert d.pop() == m.v.pop()
        elif op == 5 and n:
            assert d.popleft() == m.v.pop(0)
        elif op == 6:
            k = rnd.randrange(-20, 20)
            d.rotate(k)
            if n:
                k %= n
                m.v = m.v[-k:] + m.v[:-k] if k else m.v
        elif op == 7 and (maxlen is None or n < maxlen):
            i = rnd.randrange(-n - 2, n + 3)
            d.insert(i, x); m.v.insert(i, x)
        elif op == 8 and n:
            i = rnd.randrange(-n, n)
            del d[i]; del m.v[i]
        elif op == 9 and n:
            i = rnd.randrange(-n, n)
            d[i] = x; m.v[i] = x
            assert d[i] == x
        elif op == 10:
            d.reverse(); m.v.reverse()
        elif op == 11:
            xs = [x] * rnd.randrange(5)
            d.extend(xs)
            for y in xs:
                m.right(y)
        elif op == 12:
            xs = list(range(rnd.randrange(5)))
            d.extendleft(iter(xs))
            for y in xs:
                m.left(y)
        elif op == 13:
            k = rnd.randrange(4)
            e = d * k
            m2 = Model(maxlen)
            for y in m.v * k:
                m2.right(y)
            assert list(e) == m2.v and e.maxlen == maxlen
            if n < 40:
                d *= k
                m = m2
        elif op == 14 and n:
            y = rnd.choice(m.v)
            assert y in d and d.index(y) == m.v.index(y)
            assert d.count(y) == m.v.count(y)
            d.remove(y); m.v.remove(y)
        elif op == 15:
            assert list(d.copy()) == m.v
            assert pickle.loads(pickle.dumps(d)) == d
        elif op == 16 and rnd.random() < .1:
            d.clear(); m.v.clear()
        assert len(d) == len(m.v)
        assert list(d) == m.v, (seed, step, op)
        assert list(reversed(d)) == m.v[::-1]
        assert d.maxlen == maxlen


for seed in range(60):
    fuzz(seed)
print("fuzz ok")

# --- arguments and messages
for f in (
    lambda: deque(), lambda: deque("abc"), lambda: deque("abc", 2),
    lambda: deque(iterable="abc", maxlen=1), lambda: deque("abc", None),
    lambda: deque(1, 2, 3), lambda: deque([], -1), lambda: deque([], "x"),
    lambda: deque([], 1.5), lambda: deque(x=1), lambda: deque(5),
    lambda: deque.append([], 1), lambda: deque().append(),
    lambda: deque().append(1, 2), lambda: deque().pop(1),
    lambda: deque().pop(), lambda: deque().popleft(),
    lambda: deque([1])["a"], lambda: deque([1])[0:1],
    lambda: deque([1])[10**30], lambda: deque([1])[1], lambda: deque([1])[-2],
    lambda: deque([1]).__delitem__(1), lambda: deque([1]).__setitem__(1, 2),
    lambda: deque().index(1), lambda: deque().index(),
    lambda: deque().index(1, 2, 3, 4), lambda: deque().index(1, "a"),
    lambda: deque([1, 2, 1]).index(1, 1), lambda: deque([1, 2]).index(2, 0, 1),
    lambda: deque([1, 2, 1]).index(1, -1, 10**30),
    lambda: deque().insert(1), lambda: deque().insert("a", 1),
    lambda: deque([1], 1).insert(0, 2),
    lambda: deque().rotate("a"), lambda: deque().rotate(1, 2),
    lambda: deque() + [1], lambda: [1] + deque(), lambda: deque() * "a",
    lambda: deque("ab") + deque("c"), lambda: 2 * deque("ab"),
    lambda: deque("ab", 3) * 5, lambda: deque("ab") * -1,
    lambda: deque("ab").__iadd__(5), lambda: deque("ab").__iadd__("cd"),
    lambda: deque("ab").__imul__(1.5), lambda: deque().extend(5),
    lambda: deque().remove(3), lambda: hash(deque()),
    lambda: setattr(deque(), "maxlen", 3), lambda: deque().nope,
    lambda: setattr(deque(), "nope", 3), lambda: deque.__new__(5),
    lambda: deque.__new__(list), lambda: deque.__new__(deque, 1, 2, 3, x=5),
    lambda: deque[int], lambda: deque.__doc__, lambda: deque.__hash__,
    lambda: deque([1]).__reduce__()[:3], lambda: deque([1], 2).__reduce__()[:3],
    lambda: deque("ab").__contains__("a"), lambda: bool(deque()),
):
    show(f)

# --- comparison
a, b = deque([1, 2]), deque([1, 3])
print(a == b, a != b, a < b, a <= b, a > b, a >= b, a == deque([1, 2], 5))
print(a == [1, 2], a.__eq__([1, 2]), a.__lt__(b), a == deque([1]))
show(lambda: a < [1])
show(lambda: deque([1]) < deque(["a"]))
nan = float("nan")
print(deque([nan]) == deque([nan]), nan in deque([nan]))

# --- repr
r = deque([1], 4)
r.append(r)
print(r, str(r))


class Sub(deque):
    pass


class Own(deque):
    __slots__ = ("tag",)


s = Sub("ab", 3)
s.x = 1
print(s, type(s.copy()), type(s + s), type(s * 2), type(copy.copy(s)))
print(hasattr(copy.copy(s), "x"), copy.deepcopy(s), pickle.loads(pickle.dumps(deque([1], 2))))
o = Own([1])
o.tag = "t"
print(o, o.tag, o.__reduce__()[2])
print(weakref.ref(s)() is s)


class Init(deque):
    def __init__(self):
        super().__init__("xy")


print(list(Init()))
show(lambda: Init().copy())

# --- iterators
d = deque("abc")
it = iter(d)
print(next(it), it.__length_hint__(), list(it), it.__length_hint__())
it = reversed(d)
print(next(it), it.__length_hint__(), it.__reduce__() == (type(it), (d, 1)))
T, R = type(iter(d)), type(reversed(d))
print(T, R, list(T(d, 1)), list(R(d, 1)), list(T(d, 99)), list(T(d, -1)))
for f in (lambda: T(), lambda: T(3), lambda: T(d, "a"), lambda: T(d, 1, 2)):
    show(f)
it = iter(d)
next(it)
d.append("d")
show(lambda: next(it))
show(lambda: next(it))
it = iter(d)
d[0] = "z"
print(next(it))
p = iter(deque([1, 2, 3]))
next(p)
print(list(pickle.loads(pickle.dumps(p))), list(copy.copy(p)))


# --- changed from inside a comparison
class Evil:
    def __init__(self, d, how):
        self.d, self.how = d, how

    def __eq__(self, other):
        self.how(self.d)
        return False


for op in (lambda d: 5 in d, lambda d: d.index(5), lambda d: d.count(5),
           lambda d: d.remove(5)):
    for how in (deque.clear, deque.pop, lambda d: d.append(1)):
        e = deque()
        e.extend([Evil(e, how), 1, 2, 3])
        show(lambda: op(e))

# --- a destructor that comes back for the deque
class Back:
    def __init__(self, d):
        self.d = d

    def __del__(self):
        self.d.append("from del")


d = deque(maxlen=2)
d.extend([Back(d), 1])
d.append(2)
print(d)
d = deque()
d.append(Back(d))
d.clear()
print(d)

# --- cycles
class Node(deque):
    pass


n = Node()
n.append(n)
w = weakref.ref(n)
del n
gc.collect()
print(w())
d = deque()
d.append(iter(d))
w = weakref.ref(d)
del d
gc.collect()
print(w())
print(sorted(x for x in dir(deque) if x not in dir(object)))
