import itertools
import pickle
import traceback
import warnings
import weakref

# Frame-transparent walk_stack(None) via native itertools.islice
def inner(k, v):
    a = 1
    return traceback.StackSummary.extract(
        traceback.walk_stack(None), capture_locals=True, limit=1
    )

s = inner(3, 4)
print("frame_name:", s[0].name, "locals:", sorted(s[0].locals.items()))

# Basic islice forms
print("2arg:", list(itertools.islice(range(10), 4)))
print("2arg_none:", list(itertools.islice(range(5), None)))
print("3arg:", list(itertools.islice(range(10), 2, 6)))
print("4arg:", list(itertools.islice(range(15), 1, 12, 3)))
print("4arg_none_stop:", list(itertools.islice(range(8), 2, None, 2)))
print("skip_empty:", list(itertools.islice(range(10), 4, 1)))

# Weakref release on exhaustion
class MyIter:
    def __init__(self):
        self.n = 2
    def __iter__(self):
        return self
    def __next__(self):
        if self.n <= 0:
            raise StopIteration
        self.n -= 1
        return self.n

mi = MyIter()
wr = weakref.ref(mi)
it = itertools.islice(mi, 1)
del mi
print("next1:", next(it))
try:
    next(it)
except StopIteration:
    pass
print("wr_dead:", wr() is None)

# Pickle roundtrip
it2 = itertools.islice(iter([10, 20, 30, 40, 50]), 1, 5, 2)
print("before_pickle:", next(it2))
with warnings.catch_warnings():
    warnings.simplefilter("ignore", DeprecationWarning)
    it3 = pickle.loads(pickle.dumps(it2))
print("after_pickle:", list(it3))

# Subclassing
class SubISlice(itertools.islice):
    pass
sub = SubISlice(range(6), 1, 5, 2)
sub.tag = "ok"
print("sub:", list(sub), sub.tag)
