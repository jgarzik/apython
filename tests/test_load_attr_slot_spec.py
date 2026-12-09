"""Tests for OP_LOAD_ATTR_SLOT inline cache specialization (ST + MT)."""

import dis
import threading


class Box:
    __slots__ = ("x", "y")

    def __init__(self, x, y=10):
        self.x = x
        self.y = y


class SubBox(Box):
    __slots__ = ("z",)

    def __init__(self, x, y, z):
        super().__init__(x, y)
        self.z = z


class DictSubBox(Box):
    def __init__(self, x, y, extra):
        super().__init__(x, y)
        self.extra = extra


class FallbackBox:
    __slots__ = ("x",)

    def __getattr__(self, name):
        return f"fallback:{name}"


class TailStr(str):
    __slots__ = ("tag", "count")

    def __new__(cls, s, tag, count):
        obj = super().__new__(cls, s)
        obj.tag = tag
        obj.count = count
        return obj


def read_x(o):
    return o.x


def add_xy(o):
    return o.x + o.y


def inc_loop(o, n):
    for _ in range(n):
        o.x = o.x + 1
    return o.x


# 1. Warm S0 and S1 slot reads
b = Box(1, 20)
for _ in range(10):
    assert read_x(b) == 1
    assert add_xy(b) == 21
assert inc_loop(b, 50) == 51

# 2. co_code de-specializes OP_LOAD_ATTR_SLOT back to LOAD_ATTR
ops = [ins.opname for ins in dis.get_instructions(read_x)]
assert "LOAD_ATTR" in ops, ops

# 3. Unset / deleted slot deopts cleanly -> AttributeError
b2 = Box(7, 8)
assert read_x(b2) == 7
del b2.x
try:
    read_x(b2)
    assert False, "expected AttributeError"
except AttributeError:
    pass
b2.x = 99
assert read_x(b2) == 99

# 4. Unset slot with __getattr__ fallback
fb = FallbackBox()
fb.x = "present"
for _ in range(5):
    assert read_x(fb) == "present"
del fb.x
for _ in range(5):
    assert read_x(fb) == "fallback:x"
fb.x = "restored"
assert read_x(fb) == "restored"

# 5. Subclasses (slotted and with __dict__)
sb = SubBox(2, 3, 4)
db = DictSubBox(5, 6, "hi")
for _ in range(5):
    assert sb.x == 2 and sb.y == 3 and sb.z == 4
    assert db.x == 5 and db.y == 6 and db.extra == "hi"

# 6. Negative tail-slot offsets on str subclasses
ts = TailStr("hello", "t1", 42)
for _ in range(5):
    assert ts == "hello" and ts.tag == "t1" and ts.count == 42
del ts.tag
try:
    _ = ts.tag
    assert False, "expected AttributeError"
except AttributeError:
    pass

# 7. Class mutation invalidation (replace slot with property, custom __getattribute__, __class__)
class Mut:
    __slots__ = ("v",)

    def __init__(self, v):
        self.v = v


def read_v(o):
    return o.v


m = Mut(10)
for _ in range(5):
    assert read_v(m) == 10

orig_descr = Mut.v
Mut.v = property(lambda self: 777)
for _ in range(5):
    assert read_v(m) == 777

Mut.v = orig_descr
for _ in range(5):
    assert read_v(m) == 10

Mut.__getattribute__ = lambda self, name: f"hook:{name}"
for _ in range(5):
    assert read_v(m) == "hook:v"
del Mut.__getattribute__
for _ in range(5):
    assert read_v(m) == 10


class AltA:
    __slots__ = ("m", "z")

    def __init__(self, m, z):
        self.m = m
        self.z = z


class AltB(AltA):
    __slots__ = ()
    m = property(lambda self: 22)


def read_m(o):
    return o.m


aa = AltA(11, 22)
for _ in range(5):
    assert read_m(aa) == 11
aa.__class__ = AltB
for _ in range(5):
    assert read_m(aa) == 22

# 8. Polymorphic site mixing slotted classes and dict classes
class Plain:
    def __init__(self, x):
        self.x = x


objs = [Box(1), SubBox(2, 3, 4), Plain(5), DictSubBox(6, 7, 8)]
for _ in range(5):
    assert [read_x(o) for o in objs] == [1, 2, 5, 6]

# 9. Free-threaded concurrent slot read/write + concurrent class mutation
errors = []


def mt_worker(tid):
    try:
        local = Box(tid, tid * 2)
        for _ in range(20000):
            local.x = local.x + 1
        assert local.x == tid + 20000
    except BaseException as e:
        errors.append(e)


threads = [threading.Thread(target=mt_worker, args=(i,)) for i in range(4)]
for t in threads:
    t.start()
for t in threads:
    t.join()
assert not errors, errors

# Concurrent invalidation of a warm OP_LOAD_ATTR_SLOT site
class RaceSlot:
    __slots__ = ("v",)

    def __init__(self, v):
        self.v = v


def race_read(o):
    return o.v


rs = RaceSlot(1)
for _ in range(5):
    assert race_read(rs) == 1

stop = False
race_errors = []


def race_reader():
    try:
        while not stop:
            val = race_read(rs)
            if val not in (1, 2):
                raise AssertionError(f"unexpected {val!r}")
    except BaseException as e:
        race_errors.append(e)


rthreads = [threading.Thread(target=race_reader) for _ in range(3)]
for t in rthreads:
    t.start()
saved = RaceSlot.v
for _ in range(200):
    RaceSlot.v = property(lambda self: 2)
    RaceSlot.v = saved
stop = True
for t in rthreads:
    t.join()
assert not race_errors, race_errors

print("ok")
