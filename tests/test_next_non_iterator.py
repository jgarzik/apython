"""Regression test: next() on non-iterator user classes must raise TypeError, not StopIteration."""


class Plain:
    pass


class IterOnly:
    def __iter__(self):
        return iter([1, 2])


class NextNone:
    __next__ = None


class Dynamic:
    pass


def check_typeerror(fn, substr):
    try:
        fn()
        assert False, "expected TypeError"
    except TypeError as exc:
        assert substr in str(exc), str(exc)


check_typeerror(lambda: next(Plain()), "'Plain' object is not an iterator")
check_typeerror(lambda: next(Plain(), 99), "'Plain' object is not an iterator")
check_typeerror(lambda: next(IterOnly()), "'IterOnly' object is not an iterator")
check_typeerror(lambda: next(IterOnly(), 99), "'IterOnly' object is not an iterator")
check_typeerror(lambda: next(NextNone()), "not callable")

d = Dynamic()
check_typeerror(lambda: next(d), "'Dynamic' object is not an iterator")
check_typeerror(lambda: next(d, 99), "'Dynamic' object is not an iterator")

Dynamic.__next__ = lambda self: 42
assert next(d) == 42
assert next(d, 99) == 42

del Dynamic.__next__
check_typeerror(lambda: next(d), "'Dynamic' object is not an iterator")
check_typeerror(lambda: next(d, 99), "'Dynamic' object is not an iterator")


# Also verify subclass inheriting __next__ works, and deleting __next__ stops it
class BaseIter:
    def __init__(self):
        self.n = 0

    def __iter__(self):
        return self

    def __next__(self):
        if self.n >= 2:
            raise StopIteration
        self.n += 1
        return self.n


class SubIter(BaseIter):
    pass


s = SubIter()
assert next(s) == 1
assert next(s) == 2
try:
    next(s)
    assert False
except StopIteration:
    pass

assert next(s, "done") == "done"
print("ALL OK")
