# Regression tests for deque, defaultdict, _deque_iterator, and PickleBuffer
from collections import deque, defaultdict
import pickle
import weakref

# 1. Weakref support on deque and PickleBuffer
d = deque([1, 2, 3])
wd = weakref.ref(d)
assert wd() is d

pb = pickle.PickleBuffer(b"hello")
wpb = weakref.ref(pb)
assert wpb() is pb

# 2. Recursive repr on deque and defaultdict
rd = deque([1, 2], maxlen=5)
rd.append(rd)
assert repr(rd) == "deque([1, 2, [...]], maxlen=5)", repr(rd)

dd = defaultdict(int)
dd[1] = dd
dd.default_factory = dd
assert repr(dd) == "defaultdict(defaultdict(..., {...}), {1: defaultdict(..., {...})})", repr(dd)

# 3. Recursive pickle and subclass slot/dict pickle on deque
class DequeWithSlots(deque):
    __slots__ = ("x", "y", "__dict__")

ds = DequeWithSlots("abc", 3)
ds.x = 10
ds.z = 20
ds.append(ds)
for proto in range(pickle.HIGHEST_PROTOCOL + 1):
    unp = pickle.loads(pickle.dumps(ds, proto))
    assert type(unp) is DequeWithSlots
    assert unp.maxlen == 3
    assert unp.x == 10 and unp.z == 20 and not hasattr(unp, "y")
    assert unp[-1] is unp

# 4. _deque_iterator & _deque_reverse_iterator pickling & mutation detection
orig = deque([10, 20, 30])
it = iter(orig)
assert next(it) == 10
it2, d2 = pickle.loads(pickle.dumps((it, orig)))
d2[1] = 200
assert list(it2) == [200, 30]

rev_cls = type(reversed(deque()))
assert list(rev_cls(deque("abc"))) == ["c", "b", "a"]

empty = deque()
eit = iter(empty)
empty.append(1)
try:
    next(eit)
    assert False, "expected RuntimeError"
except RuntimeError:
    pass

class Mutator:
    def __init__(self, target):
        self.target = target
    def __eq__(self, other):
        self.target.clear()
        return False

for op in (lambda dq: 0 in dq, lambda dq: dq.count(0), lambda dq: dq.index(0)):
    dq = deque()
    dq.append(Mutator(dq))
    try:
        op(dq)
        assert False, "expected RuntimeError"
    except RuntimeError:
        pass

print("OK")
