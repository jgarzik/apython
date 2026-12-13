# collections.namedtuple field descriptors use _collections._tuplegetter:
# data descriptor, mutable __doc__, exact repr, picklable across all protocols.

from collections import namedtuple
import inspect
import pickle

Point = namedtuple("Point", "x y")
p = Point(11, 22)

assert inspect.isdatadescriptor(Point.x)
assert Point.x.__get__(p) == 11
assert Point.x.__get__(None, Point) is Point.x
assert repr(Point.x) == "_tuplegetter(0, 'Alias for field number 0')", repr(Point.x)
assert repr(Point.y) == "_tuplegetter(1, 'Alias for field number 1')", repr(Point.y)

Point.x.__doc__ = "The x-coordinate"
assert repr(Point.x) == "_tuplegetter(0, 'The x-coordinate')", repr(Point.x)

for op in (lambda: Point.x.__set__(p, 33), lambda: Point.x.__delete__(p)):
    try:
        op()
    except AttributeError:
        pass
    else:
        raise AssertionError("expected AttributeError")

try:
    Point.x.__get__([1, 2])
except TypeError:
    pass
else:
    raise AssertionError("expected TypeError for non-tuple")

for proto in range(pickle.HIGHEST_PROTOCOL + 1):
    class NewPoint(tuple):
        x = pickle.loads(pickle.dumps(Point.x, proto))
        y = pickle.loads(pickle.dumps(Point.y, proto))

    np = NewPoint([1, 2])
    assert np.x == 1 and np.y == 2

print("OK")
