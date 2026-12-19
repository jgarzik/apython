"""object.__reduce_ex__, in the language the rest of it is written in.

CPython splits this between C and Python: `copyreg._reduce_ex` handles
protocols 0 and 1, and `reduce_newobj` in Objects/typeobject.c handles 2 and
later.  The C half is what `copy.copy(x)` and every modern pickle actually
use, and it was missing here -- `object.__reduce_ex__` raised, so copy,
deepcopy and pickle of any ordinary instance were a TypeError.  That is what
stopped tarfile, whose addfile() copies its TarInfo.

It is written here rather than in the assembly because assembling the
five-tuple means calling back into Python for __getnewargs_ex__,
__getstate__ and the list and dict iterators anyway -- and because a
reduction assembled wrongly does not fail: it makes a pickle that unpickles
into the wrong object.

A private module rather than an addition to copyreg, because copyreg is
CPython's own file whenever a CPython Lib/ is on sys.path, and an addition
there would be invisible exactly when the stdlib is in use.
src/methods/object.asm imports this by name.
"""

import copyreg
import sys as _sys
import types as _types

_unpicklable = [
    staticmethod,
    classmethod,
    _types.ClassMethodDescriptorType,
    memoryview,
    property,
    _types.CodeType,
    _types.FrameType,
    _types.TracebackType,
    _types.GeneratorType,
    _types.CoroutineType,
    _types.AsyncGeneratorType,
    _types.MappingProxyType,
    _types.ModuleType,
]
try:
    import _iocore as _iocore_mod
    _unpicklable.append(_iocore_mod.FileIO)
except Exception:
    pass
try:
    import _thread as _thread_mod
    _unpicklable.append(_thread_mod.LockType)
except Exception:
    pass
try:
    import _threadcore as _threadcore_mod
    _unpicklable.append(type(_threadcore_mod.owned_lock_new("")))
    _unpicklable.append(type(_threadcore_mod.internal_lock_new()))
except Exception:
    pass
try:
    import _random as _random_mod
    _unpicklable.append(_random_mod.Random)
except Exception:
    pass
_UNPICKLABLE_TYPES = frozenset(_unpicklable)
del _unpicklable


_MISSING = object()


def _lookup_special(obj, name):
    """Look up a special method on type(obj) without triggering __getattr__."""
    cls = type(obj)
    for base in cls.__mro__:
        d = base.__dict__
        if name in d:
            attr = d[name]
            descr_get = getattr(type(attr), "__get__", None)
            if descr_get is not None:
                return descr_get(attr, obj, cls)
            return attr
    return None


def _reduce_newobj(obj):
    """CPython's reduce_newobj: the protocol-2-and-later reduction."""
    cls = obj.__class__

    args = None
    kwargs = None
    getnewargs_ex = _lookup_special(obj, "__getnewargs_ex__")
    if getnewargs_ex is not None:
        args, kwargs = getnewargs_ex()
        if not isinstance(args, tuple):
            raise TypeError("first item of the tuple returned by "
                            "__getnewargs_ex__ must be a tuple")
        if not isinstance(kwargs, dict):
            raise TypeError("second item of the tuple returned by "
                            "__getnewargs_ex__ must be a dict")
    else:
        getnewargs = _lookup_special(obj, "__getnewargs__")
        if getnewargs is not None:
            args = getnewargs()
            if not isinstance(args, tuple):
                raise TypeError("__getnewargs__ should return a tuple")

    if kwargs:
        callable = copyreg.__newobj_ex__
        newargs = (cls, args, kwargs)
    elif args is not None:
        callable = copyreg.__newobj__
        newargs = (cls,) + args
    else:
        callable = copyreg.__newobj__
        newargs = (cls,)

    getstate = _lookup_special(obj, "__getstate__")
    state = getstate() if getstate is not None else None

    # A list or a dict subclass is rebuilt by appending and by assigning:
    # its contents cannot be handed to __new__.
    listitems = iter(obj) if isinstance(obj, list) else None
    dictitems = iter(obj.items()) if isinstance(obj, dict) else None

    return callable, newargs, state, listitems, dictitems


def object_reduce_ex(obj, protocol):
    """What object.__reduce_ex__ (and object.__reduce__ when protocol is None)
    answers.

    When called via object.__reduce_ex__(obj, protocol), a type that OVERRIDES
    __reduce__ is asked first, and its answer is the whole answer -- matching
    CPython's object___reduce_ex___impl.  When called directly via
    object.__reduce__(obj) (protocol is None), skip that dispatch so an
    overridden __reduce__ can safely call object.__reduce__(self) without
    infinite recursion.
    """
    if protocol is None:
        protocol = 0
    else:
        cls_reduce = _MISSING
        for base in type(obj).__mro__:
            if "__reduce__" in base.__dict__:
                cls_reduce = base.__dict__["__reduce__"]
                break
        if cls_reduce is not _MISSING and cls_reduce is not _OBJECT_REDUCE:
            return getattr(obj, "__reduce__")()
    cls = type(obj)
    if cls in _UNPICKLABLE_TYPES:
        raise TypeError("cannot pickle '%s' object" % (cls.__name__,))
    if cls.__module__ == "_pickle":
        raise TypeError("cannot pickle '_pickle.%s' object" % (cls.__name__,))
    if protocol >= 2:
        return _reduce_newobj(obj)
    return copyreg._reduce_ex(obj, protocol)


# object's own __reduce__, to compare a type's against.  Read once, at import,
# because the comparison runs on every pickle of every object.
_OBJECT_REDUCE = object.__reduce__
