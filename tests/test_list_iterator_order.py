"""list() acquires the iterator before asking the iterable for its size."""

from weakref import ref

events = []


class Sized:
    def __iter__(self):
        events.append("iter")
        return iter((1, 2))

    def __len__(self):
        events.append("len")
        return 2


class Hinted:
    __iter__ = Sized.__iter__

    def __length_hint__(self):
        events.append("hint")
        return 2


assert list(Sized()) == [1, 2]
assert events == ["iter", "len"]
events.clear()
assert list(Hinted()) == [1, 2]
assert events == ["iter", "hint"]


class IterFails(Sized):
    def __iter__(self):
        events.append("iter")
        raise LookupError("iterator")


events.clear()
try:
    list(IterFails())
except LookupError as exc:
    assert str(exc) == "iterator"
else:
    raise AssertionError("expected the iterator error")
assert events == ["iter"]


class Iterator:
    def __iter__(self):
        return self

    def __next__(self):
        raise AssertionError("iteration continued after the length error")


class LengthFails:
    def __iter__(self):
        iterator = Iterator()
        self.iterator_ref = ref(iterator)
        return iterator

    def __len__(self):
        raise ValueError("length")


source = LengthFails()
try:
    list(source)
except ValueError as exc:
    assert str(exc) == "length"
else:
    raise AssertionError("expected the length error")
assert source.iterator_ref() is None
