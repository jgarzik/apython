"""Attributes of a plain instance: they live in a block of values until
something needs a real __dict__, and nothing a program sees may depend on
which of the two it is."""
import copy
import gc
import pickle
import sys
import threading


class P:
    d = 5

    def __init__(self, a, b):
        self.a = a
        self.b = b

    def m(self):
        return (self.a, self.b)


class O:
    pass


def call(o):
    return o.m()


def basics():
    many = [P(i, str(i)) for i in range(100)]
    print([p.m() for p in many] == [(i, str(i)) for i in range(100)])
    for p in many:
        p.a = p.a + 1
    print(sum(p.a for p in many))
    p = many[0]
    del p.a
    try:
        p.a
    except AttributeError as e:
        print(e)
    print(vars(p))
    q = many[1]
    print(vars(q))
    q.c = 3
    print(q.__dict__)
    q.__dict__["z"] = 4
    print(q.z, call(q))


def shadowing():
    warm = [P(i, i) for i in range(8)]
    for o in warm:
        call(o)
    warm[3].m = lambda: "own"
    print([call(o) for o in warm])
    print([call(o) for o in warm])
    o = P(1, 2)
    o.d = 9
    print(o.d, P(1, 2).d, list(vars(o)))
    # A method added to the class under a name instances already have.
    P.a2 = lambda self: "class"
    x, y = P(1, 2), P(3, 4)
    y.a2 = lambda: "own"
    print([w.a2() for w in (x, y, x, y)])


def order():
    one, two = O(), O()
    one.x, one.y = 1, 2
    two.y, two.x = 1, 2
    print(list(vars(one)), list(vars(two)))
    for k in range(100):
        setattr(one, "k%d" % k, k)
    print(len(vars(one)), one.k0, one.k99, list(vars(one))[:4])

    class Branchy:
        pass
    good = 0
    for i in range(500):
        o = Branchy()
        if i % 2:
            o.q = 1
        o.r = 2
        o.s = i
        good += list(vars(o).items()) == (
            [("q", 1)] if i % 2 else []) + [("r", 2), ("s", i)]
    print(good)


def odd_names():
    class S(str):
        pass
    o = O()
    setattr(o, S("x"), 1)
    print(o.x)
    setattr(o, "".join(["x", "yy"]), 4)
    print(getattr(o, "".join(["xy", "y"])), hasattr(o, "x"), hasattr(o, "no"))
    print(getattr(o, S("xyy")))


def other_class():
    class Q(P):
        pass
    z = Q(1, 2)
    z.__class__ = P
    print(z.m(), type(z) is P)
    w = P(3, [4])
    print(copy.copy(w).m(), copy.deepcopy(w).m(),
          pickle.loads(pickle.dumps(w)).m())
    z.__dict__ = {"a": 7, "b": 8}
    print(z.m())
    del z.__dict__
    print(vars(z))


def lifetimes():
    log = []

    class D:
        def __del__(self):
            log.append(self.n)
    t = D()
    t.n = 1
    t.other = D()
    t.other.n = 2
    del t
    print(log)
    c = D()
    c.n = 3
    c.me = c
    del c
    gc.collect()
    print(log)
    t = D()
    t.n = 4
    t.other = D()
    t.other.n = 5
    t.other = t.n = 6
    print(log)
    v = object()
    o = O()
    o.x = v
    before = sys.getrefcount(v)
    o.x = None
    print(before - sys.getrefcount(v))


def threads():
    shared = [P(i, i) for i in range(2000)]
    bad = []
    start = threading.Barrier(4)

    def work(n):
        start.wait()
        for i, o in enumerate(shared):
            if o.a != i or call(o) != (i, i):
                bad.append(i)
            setattr(o, "t%d" % n, n)
    ts = [threading.Thread(target=work, args=(n,)) for n in range(4)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    print(len(bad), all(len(vars(o)) == 6 for o in shared))


for f in (basics, shadowing, order, odd_names, other_class, lifetimes,
          threads):
    print(f.__name__)
    f()
