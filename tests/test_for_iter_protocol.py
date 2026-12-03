# Regression tests for GET_ITER (for-loop) iterator protocol validation

class BadIterObj:
    def __iter__(self):
        return object()

class BadIterInt:
    def __iter__(self):
        return 42

class RaisingIterWithGetItem:
    def __iter__(self):
        raise ZeroDivisionError("from __iter__")
    def __getitem__(self, i):
        return i

class NeitherIterNorGetItem:
    pass

class GetItemOnly:
    def __getitem__(self, i):
        if i < 3:
            return i * 10
        raise IndexError

for cls, exc_type in (
    (BadIterObj, TypeError),
    (BadIterInt, TypeError),
    (RaisingIterWithGetItem, ZeroDivisionError),
    (NeitherIterNorGetItem, TypeError),
):
    try:
        for _ in cls():
            pass
        assert False, f"expected {exc_type.__name__} for {cls.__name__}"
    except exc_type as e:
        print(cls.__name__, type(e).__name__)

out = []
for x in GetItemOnly():
    out.append(x)
assert out == [0, 10, 20], out
print("GetItemOnly:", out)

# Immediate int is not iterable
try:
    for _ in 123:
        pass
    assert False
except TypeError as e:
    print("int:", type(e).__name__, str(e))

# Refcount must not drop when GET_ITER raises on an existing object
import sys
for obj in (NeitherIterNorGetItem(), BadIterObj(), RaisingIterWithGetItem()):
    rc0 = sys.getrefcount(obj)
    for _ in range(5):
        try:
            for _ in obj:
                pass
        except (TypeError, ZeroDivisionError):
            pass
    assert sys.getrefcount(obj) == rc0, (type(obj).__name__, rc0, sys.getrefcount(obj))
print("refcount ok")
