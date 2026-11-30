import collections
import copy
import io
import pickle
import _pickle


# 1. collections.defaultdict and deque __module__
assert collections.defaultdict.__module__ == "collections", collections.defaultdict.__module__
assert collections.deque.__module__ == "collections", collections.deque.__module__
assert b"ccollections\ndefaultdict" in pickle.dumps(collections.defaultdict(), 0)
assert b"ccollections\ndefaultdict" in pickle.dumps(collections.defaultdict(), 2)


# 2. _pickle.dump/dumps/load/loads are non-descriptor callables (like C builtins)
class Holder:
    dump = _pickle.dump
    dumps = _pickle.dumps
    load = _pickle.load
    loads = _pickle.loads


h = Holder()
buf = io.BytesIO()
h.dump(123, buf, -1)
buf.seek(0)
assert h.load(buf) == 123
assert h.loads(h.dumps([1, 2, 3], 4)) == [1, 2, 3]


# 3. Overridden __reduce__ calling object.__reduce__(self) does not recurse
class CallsBaseReduce:
    def __init__(self, x):
        self.x = x

    def __reduce__(self):
        return object.__reduce__(self)


cbr = CallsBaseReduce(42)
for proto in range(pickle.HIGHEST_PROTOCOL + 1):
    cbr2 = pickle.loads(pickle.dumps(cbr, proto))
    assert type(cbr2) is CallsBaseReduce and cbr2.x == 42


# 4. set and frozenset subclasses preserve __dict__ and __slots__
class MySet(set):
    pass


class MyFrozenSet(frozenset):
    pass


class SlotSet(set):
    __slots__ = ("tag",)


ms = MySet({"a", "b"})
ms.foo = 99
for proto in range(pickle.HIGHEST_PROTOCOL + 1):
    ms2 = pickle.loads(pickle.dumps(ms, proto))
    assert type(ms2) is MySet and ms2 == ms and ms2.__dict__ == {"foo": 99}
    assert ms2.__dict__ is not ms.__dict__

ms_c = copy.copy(ms)
assert type(ms_c) is MySet and ms_c == ms and ms_c.__dict__ == {"foo": 99}

mfs = MyFrozenSet({"x", "y"})
mfs.bar = 7
mfs2 = pickle.loads(pickle.dumps(mfs, 4))
assert type(mfs2) is MyFrozenSet and mfs2 == mfs and mfs2.__dict__ == {"bar": 7}

ss = SlotSet([1, 2])
ss.tag = "ok"
ss2 = pickle.loads(pickle.dumps(ss, 4))
assert type(ss2) is SlotSet and ss2 == ss and ss2.tag == "ok"


# 5. Non-memory io streams raise TypeError on pickle (never PicklingError)
b = io.BytesIO(b"hello")
unpicklables = [
    io.BufferedReader(io.BytesIO(b"abc")),
    io.BufferedWriter(io.BytesIO()),
    io.BufferedRandom(io.BytesIO(b"abc")),
    io.TextIOWrapper(io.BytesIO(b"abc"), encoding="utf-8"),
    io.FileIO("/dev/null", "rb"),
]
try:
    for obj in unpicklables:
        for proto in range(pickle.HIGHEST_PROTOCOL + 1):
            try:
                pickle.dumps(obj, proto)
            except TypeError:
                pass
            else:
                raise AssertionError(f"{type(obj).__name__} proto={proto} did not raise TypeError")
finally:
    unpicklables[-1].close()

# StringIO remains picklable (protocols 2+)
sio = io.StringIO("hello\nworld")
sio.read(5)
for proto in range(2, pickle.HIGHEST_PROTOCOL + 1):
    sio2 = pickle.loads(pickle.dumps(sio, proto))
    assert sio2.getvalue() == "hello\nworld"
    assert sio2.tell() == 5

print("OK")
