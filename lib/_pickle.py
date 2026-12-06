"""_pickle - AN ALIAS FOR THE PURE-PYTHON IMPLEMENTATION, NOT A C ACCELERATOR.

CPython ships `_pickle` as a C extension and the module above it --
pickle -- prefers it over the Python code in the same file.  There is
no C accelerator here; the Python half is the whole implementation, and it
works.

This module exists for one reason: `test.support.import_fresh_module`
returns **None** when a module named in its `fresh` list cannot be imported,
and a test file that then does `module.__dict__` dies on
"'NoneType' object has no attribute '__dict__'" while its body is still
executing.  That takes every test in the file with it -- test_datetime is
3,513 of them -- and the code under test is the pure implementation, which is
present and correct.

So importing this succeeds and gives back the same objects the pure module
defines.  Nothing here is faster than what it re-exports, and no number
measured through it should be read as native speed.  doc/divergences.md records
the arrangement.
"""

# pickle.py guards its import of this and falls back to its own Pickler and
# Unpickler, which is the whole implementation here.  No names are re-exported
# for the reason _json.py gives: pickle would take them as the fast path, and
# they would be the slow one wearing its name.
#
# PickleBuffer is the exception, and it is not an accelerator: it is a TYPE,
# and protocol 5 is defined in terms of it.  CPython has nowhere else to put
# it -- `from _pickle import PickleBuffer` at pickle.py's module scope is the
# only way in -- so without it the whole out-of-band buffer protocol is
# missing and pickle.py's own `dispatch[PickleBuffer]` arm is unreachable.


from _picklecore import PickleBuffer


# The nine names CPython's _pickle also publishes, resolved on first use.
#
# The comment above says they were left out so that pickle.py would not take
# them as a fast path.  That was the wrong half of the trade, and it cost 855
# tests: `import _pickle` SUCCEEDS here, so test_pickle sets
# has_c_implementation and then does, at class-body scope,
#
#     from _pickle import dump, dumps, load, loads, Pickler, Unpickler
#
# which raises ImportError and takes the whole module down before a single
# test runs.  A stand-in that answers `import` but not `from ... import` is
# the half-implemented-is-worse shape.
#
# They cannot be plain assignments: pickle.py reaches for PickleBuffer above
# at its line 43, long before it has defined a Pickler, so importing pickle
# from here at module scope is circular.  PEP 562's module __getattr__ defers
# the lookup to the first ACCESS, which is pickle.py's own line 1818 -- by
# then pickle is fully executed, and the objects handed back are its own.
# So `pickle.Pickler is pickle._Pickler` either way, exactly as the
# except-ImportError branch would have left it, and nothing is a slow
# implementation wearing a fast name: there is only one implementation.
_FORWARDED = {
    "PickleError": "PickleError",
    "PicklingError": "PicklingError",
    "UnpicklingError": "UnpicklingError",
    "Pickler": "_Pickler",
    "Unpickler": "_Unpickler",
    "dump": "_dump",
    "dumps": "_dumps",
    "load": "_load",
    "loads": "_loads",
}


class _BuiltinFunc:
    """Non-descriptor callable wrapper matching C builtin functions.

    Assigning _pickle.dump as a class attribute (as pickletester.CPickleTests
    does) must not bind `self` as the first argument.
    """

    def __init__(self, fn, name):
        self._fn = fn
        self.__name__ = name
        self.__qualname__ = name
        self.__doc__ = getattr(fn, "__doc__", None)
        self.__module__ = "_pickle"

    def __call__(self, *args, **kwargs):
        return self._fn(*args, **kwargs)


_FUNC_NAMES = frozenset(("dump", "dumps", "load", "loads"))


def __getattr__(name):
    try:
        source = _FORWARDED[name]
    except KeyError:
        raise AttributeError(
            "module %r has no attribute %r" % (__name__, name)) from None
    import pickle
    value = getattr(pickle, source)
    if name in _FUNC_NAMES:
        value = _BuiltinFunc(value, name)
    globals()[name] = value         # resolve once; __getattr__ is the slow path
    return value


def __dir__():
    return sorted(set(globals()) | set(_FORWARDED))
