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
from _iocore import (
    _final_type, _freeze_type, _none_if_unset, _opaque_base_type)
from _operator import index as _index
import sys as _sys
import _thread

_repr_running = set()


@_opaque_base_type
class defaultdict(dict):
    """defaultdict(default_factory=None, /, [...]) --> dict with default factory

The default factory is called without arguments to produce
a new value when a key is not present, in __getitem__ only.
A defaultdict compares equal to a dict with the same items.
All remaining arguments are treated the same as if they were
passed to the dict constructor, including keyword arguments.
"""

    # dict's own lookup calls __missing__ for a subclass, so there is no
    # __getitem__ here; one would cost every read its direct path.

    __module__ = "collections"
    __slots__ = {"default_factory":
                 "Factory for default value called by __missing__()."}

    def __init__(self, default_factory=None, /, *args, **kwargs):
        if default_factory is not None and not callable(default_factory):
            raise TypeError("first argument must be callable or None")
        super().__init__(*args, **kwargs)
        self.default_factory = default_factory

    def __missing__(self, key, /):
        """__missing__(key) # Called by __getitem__ for missing key; pseudo-code:
  if self.default_factory is None: raise KeyError((key,))
  self[key] = value = self.default_factory()
  return value
"""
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

    def copy(self, /):
        """D.copy() -> a shallow copy of D."""
        return type(self)(self.default_factory, self)

    __copy__ = copy

    def __reduce__(self, /):
        """Return state information for pickling."""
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


# _tuplegetter(index, doc) -- tuple item data descriptor for namedtuple.
@_final_type
class _tuplegetter:
    __slots__ = ("_index", "__doc__")
    __module__ = "collections"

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

import _impcore
_impcore._as_builtins(globals())
_none_if_unset(defaultdict.default_factory)
_freeze_type(defaultdict)
_freeze_type(_tuplegetter)
del _impcore, _final_type, _freeze_type, _none_if_unset, _opaque_base_type
