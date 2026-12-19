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
# back, which is the arrangement CPython uses.  deque and its iterators are
# native (src/modules/deque.asm).
#
# _count_elements is deliberately absent.  CPython's collections has a
# pure-Python fallback for it and takes it when the import fails, so supplying
# it in Python would replace a working fallback with a copy of it.

__all__ = ["deque", "defaultdict", "OrderedDict", "_tuplegetter"]

import _collections_abc
from _collectionscore import (
    deque, _deque_iterator, _deque_reverse_iterator)
from _operator import index as _index
import sys as _sys
import _thread
import _threadcore
from _weakref import proxy as _proxy
from types import GenericAlias as _GenericAlias
from types import MappingProxyType as _MappingProxyType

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


class _ODLink:
    __slots__ = ("prev", "next", "key", "__weakref__")


class _odict_iterator:
    __module__ = "collections"
    __slots__ = ("_od", "_kind", "_rev", "_state", "_curr", "_remaining")

    def __init__(self, od, kind, rev):
        self._od = od
        self._kind = kind       # 0=keys, 1=values, 2=items
        self._rev = rev
        self._state = od._od_state
        root = od._od_root
        self._curr = root.prev if rev else root.next
        self._remaining = len(od)

    def __iter__(self):
        return self

    def __next__(self):
        od = self._od
        if od is None:
            raise StopIteration
        if od._od_state != self._state:
            raise RuntimeError("OrderedDict mutated during iteration")
        curr = self._curr
        if curr is od._od_root:
            self._od = None
            self._curr = None
            self._remaining = 0
            raise StopIteration
        key = curr.key
        self._curr = curr.prev if self._rev else curr.next
        if self._remaining > 0:
            self._remaining -= 1
        kind = self._kind
        if kind == 0:
            return key
        if kind == 1:
            return od[key]
        return (key, od[key])

    def __length_hint__(self):
        od = self._od
        if od is None:
            return 0
        return self._remaining

    def __reduce__(self):
        od = self._od
        items = []
        if od is not None and od._od_state == self._state:
            root = od._od_root
            curr = self._curr
            rev = self._rev
            kind = self._kind
            while curr is not root:
                key = curr.key
                if kind == 0:
                    items.append(key)
                elif kind == 1:
                    items.append(od[key])
                else:
                    items.append((key, od[key]))
                curr = curr.prev if rev else curr.next
        return (iter, (items,))


class _OrderedDictKeysView(_collections_abc.KeysView):
    __module__ = "collections"

    @property
    def mapping(self):
        return _MappingProxyType(self._mapping)

    def __iter__(self):
        return _odict_iterator(self._mapping, 0, False)

    def __reversed__(self):
        return _odict_iterator(self._mapping, 0, True)


class _OrderedDictValuesView(_collections_abc.ValuesView):
    __module__ = "collections"

    @property
    def mapping(self):
        return _MappingProxyType(self._mapping)

    def __iter__(self):
        return _odict_iterator(self._mapping, 1, False)

    def __reversed__(self):
        return _odict_iterator(self._mapping, 1, True)


class _OrderedDictItemsView(_collections_abc.ItemsView):
    __module__ = "collections"

    @property
    def mapping(self):
        return _MappingProxyType(self._mapping)

    def __iter__(self):
        return _odict_iterator(self._mapping, 2, False)

    def __reversed__(self):
        return _odict_iterator(self._mapping, 2, True)


_od_marker = object()


class OrderedDict(dict):
    """Dictionary that remembers insertion order."""

    __module__ = "collections"
    __slots__ = ("_od_hardroot", "_od_root", "_od_map", "_od_state",
                 "__dict__", "__weakref__")

    def __new__(cls, /, *args, **kwds):
        self = dict.__new__(cls)
        hardroot = _ODLink()
        root = _proxy(hardroot)
        root.prev = root.next = root
        self._od_hardroot = hardroot
        self._od_root = root
        self._od_map = {}
        self._od_state = 0
        return self

    def __init__(self, other=(), /, **kwds):
        self.__update(other, **kwds)

    def __setitem__(self, key, value, dict_setitem=dict.__setitem__,
                    dict_contains=dict.__contains__, proxy=_proxy, Link=_ODLink):
        if not dict_contains(self, key):
            link = Link()
            self._od_map[key] = link
            root = self._od_root
            last = root.prev
            link.prev, link.next, link.key = last, root, key
            last.next = link
            root.prev = proxy(link)
            self._od_state += 1
        dict_setitem(self, key, value)

    def __delitem__(self, key, dict_delitem=dict.__delitem__):
        dict_delitem(self, key)
        link = self._od_map.pop(key)
        link_prev = link.prev
        link_next = link.next
        link_prev.next = link_next
        link_next.prev = link_prev
        link.prev = None
        link.next = None
        self._od_state += 1

    def __iter__(self):
        return _odict_iterator(self, 0, False)

    def __reversed__(self):
        return _odict_iterator(self, 0, True)

    def clear(self):
        root = self._od_root
        root.prev = root.next = root
        self._od_map.clear()
        dict.clear(self)
        self._od_state += 1

    def popitem(self, last=True):
        if not self:
            raise KeyError("dictionary is empty")
        root = self._od_root
        if last:
            link = root.prev
            link_prev = link.prev
            link_prev.next = root
            root.prev = link_prev
        else:
            link = root.next
            link_next = link.next
            root.next = link_next
            link_next.prev = root
        key = link.key
        del self._od_map[key]
        value = dict.pop(self, key)
        self._od_state += 1
        return key, value

    def move_to_end(self, key, last=True):
        link = self._od_map[key]
        link_prev = link.prev
        link_next = link.next
        soft_link = link_next.prev
        link_prev.next = link_next
        link_next.prev = link_prev
        root = self._od_root
        if last:
            tail = root.prev
            link.prev = tail
            link.next = root
            root.prev = soft_link
            tail.next = link
        else:
            head = root.next
            link.prev = root
            link.next = head
            head.prev = soft_link
            root.next = link
        self._od_state += 1

    update = __update = _collections_abc.MutableMapping.update

    def keys(self):
        return _OrderedDictKeysView(self)

    def items(self):
        return _OrderedDictItemsView(self)

    def values(self):
        return _OrderedDictValuesView(self)

    __ne__ = _collections_abc.MutableMapping.__ne__

    def pop(self, key, default=_od_marker):
        result = dict.pop(self, key, _od_marker)
        if result is not _od_marker:
            link = self._od_map.pop(key)
            link_prev = link.prev
            link_next = link.next
            link_prev.next = link_next
            link_next.prev = link_prev
            link.prev = None
            link.next = None
            self._od_state += 1
            return result
        if default is _od_marker:
            raise KeyError(key)
        return default

    def setdefault(self, key, default=None):
        if key in self:
            return self[key]
        self[key] = default
        return default

    def __repr__(self):
        if not self:
            return "%s()" % (type(self).__name__,)
        rkey = (id(self), _thread.get_ident())
        if rkey in _repr_running:
            return "..."
        _repr_running.add(rkey)
        try:
            return "%s(%r)" % (type(self).__name__, dict(self.items()))
        finally:
            _repr_running.discard(rkey)

    def __reduce__(self):
        state = self.__getstate__()
        if state:
            if isinstance(state, tuple):
                state, slots = state
            else:
                slots = {}
            state = state.copy() if state else {}
            slots = slots.copy() if slots else {}
            for k in ("_od_hardroot", "_od_root", "_od_map", "_od_state"):
                slots.pop(k, None)
            if slots:
                state = (state or None, slots)
            else:
                state = state or None
        return self.__class__, (), state, None, iter(self.items())

    def copy(self):
        return self.__class__(self)

    @classmethod
    def fromkeys(cls, iterable, value=None):
        self = cls()
        for key in iterable:
            self[key] = value
        return self

    def __eq__(self, other):
        if isinstance(other, OrderedDict):
            if len(self) != len(other):
                return False
            if not dict.__eq__(self, other):
                return False
            state1 = self._od_state
            state2 = other._od_state
            r1 = self._od_root
            r2 = other._od_root
            n1 = r1.next
            n2 = r2.next
            while n1 is not r1 and n2 is not r2:
                eq = (n1.key == n2.key)
                if self._od_state != state1 or other._od_state != state2:
                    raise RuntimeError("OrderedDict mutated during iteration")
                if not eq:
                    return False
                n1 = n1.next
                n2 = n2.next
            return n1 is r1 and n2 is r2
        return dict.__eq__(self, other)

    def __ior__(self, other):
        self.update(other)
        return self

    def __or__(self, other):
        if not isinstance(other, dict):
            return NotImplemented
        new = self.__class__(self)
        new.update(other)
        return new

    def __ror__(self, other):
        if not isinstance(other, dict):
            return NotImplemented
        new = self.__class__(other)
        new.update(self)
        return new

    __class_getitem__ = classmethod(_GenericAlias)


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
