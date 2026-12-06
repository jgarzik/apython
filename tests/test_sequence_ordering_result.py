"""List and tuple ordering return the result of the decisive comparison."""

from operator import ge, gt, le, lt


class Result:
    def __bool__(self):
        raise ValueError("ordering result was coerced")


result = Result()


class Element:
    def __eq__(self, other):
        return []  # The equality scan does use truth testing.

    def __lt__(self, other):
        return result

    __le__ = __gt__ = __ge__ = __lt__


for sequence in (list, tuple):
    left = sequence((0, Element()))
    right = sequence((0, Element()))
    for compare in (lt, le, gt, ge):
        assert compare(left, right) is result
    assert left != right
