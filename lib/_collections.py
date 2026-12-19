# _collections - the C accelerator module CPython's collections/__init__.py
# reaches for.
#
# It opens with `from _collections import deque` / `defaultdict` in a
# try/except ImportError and exports both from __all__ regardless -- so with
# no _collections at all, `from collections import deque` was an ImportError
# rather than a slower deque.  That blocked contextlib, typing, shlex, glob,
# webbrowser, bdb and the rest of their dependents from importing at all.
#
# So the implementations live here and collections/__init__.py imports them
# back, which is the arrangement CPython uses.  deque and OrderedDict are
# native (src/modules/deque.asm, src/modules/odict.asm).
#
# _count_elements is deliberately absent.  CPython's collections has a
# pure-Python fallback for it and takes it when the import fails, so supplying
# it in Python would replace a working fallback with a copy of it.

__all__ = ["deque", "defaultdict", "OrderedDict", "_tuplegetter"]

from _collectionscore import (
    OrderedDict, deque, _deque_iterator, _deque_reverse_iterator)
from _operator import index as _index
import sys as _sys
import _thread

_repr_running = set()


class defaultdict(dict):
    __module__ = "collections"
    """defaultdict(default_factory=None, /, [...]) --> dict with a default.

    A real dict subclass, which is not a detail: isinstance(d, dict) is what
    json, pprint, copy and a great deal of ordinary code branch on, and every
    dict method this class does not mention -- setdefault, clear, popitem,
    fromkeys, ==, reversed -- is inherited rather than forwarded.  It used to
    be a plain class holding a dict in self._data, and CPython's own
    test_defaultdict reported 988 errors against it.

    __missing__ is the whole of the default behaviour, and the interpreter
    already consults it on any dict subclass: dict_subscript checks the type
    and calls it, so `d[k]` reaches this without a __getitem__ here.  Defining
    one would be worse than redundant -- it would force a mapping slot table
    of this class's own and lose the direct read.
    """

    __slots__ = ("default_factory",)

    def __init__(self, default_factory=None, /, *args, **kwargs):
        if default_factory is not None and not callable(default_factory):
            raise TypeError("first argument must be callable or None")
        super().__init__(*args, **kwargs)
        self.default_factory = default_factory

    def __missing__(self, key):
        if self.default_factory is None:
            raise KeyError(key)
        value = self.default_factory()
        self[key] = value
        return value

    def __repr__(self):
        key = (id(self), _thread.get_ident())
        if key in _repr_running:
            return "%s(..., %s)" % (type(self).__name__, "{...}" if self else "{}")
        _repr_running.add(key)
        try:
            return "%s(%r, %s)" % (type(self).__name__, self.default_factory,
                                   dict.__repr__(self))
        finally:
            _repr_running.discard(key)

    def copy(self):
        return type(self)(self.default_factory, self)

    __copy__ = copy

    def __reduce__(self):
        args = () if self.default_factory is None else (self.default_factory,)
        return type(self), args, None, None, iter(self.items())

    # The three merge operators answer a defaultdict, keeping the factory, as
    # CPython's do -- dict's own would hand back a plain dict.
    def __or__(self, other):
        if not isinstance(other, dict):
            return NotImplemented
        new = self.copy()
        new.update(other)
        return new

    def __ror__(self, other):
        if not isinstance(other, dict):
            return NotImplemented
        new = type(self)(self.default_factory, other)
        new.update(self)
        return new

    def __ior__(self, other):
        self.update(other)
        return self


# _tuplegetter(index, doc) -- tuple item data descriptor for namedtuple.
class _tuplegetter:
    __slots__ = ("_index", "__doc__")

    def __new__(cls, index, doc, /):
        idx = _index(index)
        if idx < -(_sys.maxsize + 1) or idx > _sys.maxsize:
            raise OverflowError("cannot fit 'int' into an index-sized integer")
        self = object.__new__(cls)
        self._index = idx
        self.__doc__ = doc
        return self

    def __get__(self, instance, owner=None):
        if instance is None:
            return self
        if not isinstance(instance, tuple):
            raise TypeError(
                "descriptor for index '%d' for tuple subclasses "
                "doesn't apply to '%s' object"
                % (self._index, type(instance).__name__)
            )
        idx = self._index
        if idx < 0 or idx >= len(instance):
            raise IndexError("tuple index out of range")
        return tuple.__getitem__(instance, idx)

    def __set__(self, instance, value):
        raise AttributeError("can't set attribute")

    def __delete__(self, instance):
        raise AttributeError("can't delete attribute")

    def __repr__(self):
        return "%s(%d, %r)" % (type(self).__name__, self._index, self.__doc__)

    def __reduce__(self):
        return (type(self), (self._index, self.__doc__))


def _count_elements(mapping, iterable):
    """Tally elements from the iterable."""
    mapping_get = mapping.get
    for elem in iterable:
        mapping[elem] = mapping_get(elem, 0) + 1
