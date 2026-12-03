"""Regression test for __bases__ assignment preserving solid best_base."""
import gc
from typing import Generic, NamedTuple, TypeVar

T = TypeVar("T")


class Mixin:
    __slots__ = ()


class TSub(tuple):
    __slots__ = ()


TSub.__bases__ = (Mixin, tuple)
assert TSub.__bases__ == (Mixin, tuple)
assert TSub.__base__ is tuple, f"expected tuple, got {TSub.__base__!r}"
x = TSub((1, 2, 3))
assert x == (1, 2, 3)
del x
gc.collect()


class Y(Generic[T], NamedTuple):
    x: T


assert Y.__bases__ == (Generic, tuple)
assert Y.__base__ is tuple, f"expected tuple, got {Y.__base__!r}"
a = Y[int](3)
assert type(a) is Y
assert a.x == 3
del a
gc.collect()

print("OK")
