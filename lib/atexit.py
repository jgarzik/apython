"""atexit - callbacks to run at interpreter shutdown.

CPython's is a C module because the interpreter calls into it from its own
teardown.  Here `register` records the callbacks, `_run_exitfuncs` runs them,
and the interpreter calls `_run_exitfuncs` on its way out
(src/shutdown.asm), after threading._shutdown() and before finalization
begins -- the order Py_FinalizeEx uses.
"""

import _impcore

_registry = getattr(_impcore, "_atexit_registry", None)
if _registry is None:
    _registry = []
    _impcore._atexit_registry = _registry


def register(*args, **kwargs):
    """Record func to be called at exit.  Returns func, so it can be used as
    a decorator."""
    if not args:
        raise TypeError("register() takes at least 1 argument (0 given)")
    func, *args = args
    if not callable(func):
        raise TypeError("the first argument must be callable")
    _registry.append((func, args, kwargs))
    return func


def unregister(func):
    """Remove every registration of func.  Not an error if there are none."""
    _registry[:] = [e for e in _registry if e[0] != func]


def _clear():
    _registry.clear()


def _ncallbacks():
    return len(_registry)


def _run_exitfuncs():
    """Run the callbacks, last registered first.

    An exception in one does not stop the others and does not propagate:
    report it through sys.unraisablehook (with audit event) and carry on.
    """
    while _registry:
        func, args, kwargs = _registry.pop()
        try:
            func(*args, **kwargs)
        except BaseException as exc:
            _impcore._write_unraisable(
                exc, "Exception ignored in atexit callback", func
            )


_impcore._atexit_run = _run_exitfuncs

_impcore._as_builtins(globals())
