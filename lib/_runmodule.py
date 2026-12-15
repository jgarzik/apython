"""_runmodule - what `apython -m <module>` runs.

CPython's is runpy._run_module_as_main, and it is Python there for the same
reason it is Python here: finding a module means walking sys.path and asking
the import machinery, and neither exists until the interpreter has finished
starting.  So `-m` becomes a fixed bootstrap command in main.asm -- the
module name is left in sys.argv[0], which is where this reads it and where
CPython leaves the module's own file once it is resolved.

What it does NOT do is import the module.  Importing would run the body under
its own name and then again as __main__, which is both wrong and visible.  So
the source file is found, compiled, and executed in __main__'s existing
namespace -- the one main.asm already built, with __builtins__ in it.

`importlib` is deliberately not used: it is CPython's own Python package and
does not ship in lib/, so a standalone interpreter would have nothing to
call.  The parent package of a dotted name IS imported, because that is the
only way to know where to look for the child, and CPython imports it too.
"""

import sys

# The three shapes a name can resolve to, in the order CPython tries them.
# A package runs its __main__ submodule; there is no fallback to __init__,
# because `python -m json` is an error rather than a run of json/__init__.py.
_SUFFIXES = ("/__main__.py", ".py")


def _search_path(name):
    """Where to look for the last component of `name`.

    For a dotted name that is the parent package's __path__, which means the
    parent has to be imported first.  CPython does the same, and the side
    effects of importing a package to run its submodule are its own business.
    """
    parts = name.split(".")
    if len(parts) == 1:
        return sys.path, parts[0], ""
    parent = ".".join(parts[:-1])
    mod = __import__(parent)
    for part in parts[1:-1]:
        mod = getattr(mod, part)
    path = getattr(mod, "__path__", None)
    if path is None:
        raise ImportError("%s is not a package" % (parent,), name=parent)
    return list(path), parts[-1], parent


def _exists(path):
    try:
        import posix

        posix.stat(path)
        return True
    except OSError:
        return False


def _find(name):
    """-> (path, package name, spec name) for the file to run, or raise ImportError."""
    search, leaf, parent = _search_path(name)
    for d in search:
        base = d or "."
        for suffix in _SUFFIXES:
            cand = base + "/" + leaf + suffix
            if _exists(cand):
                if suffix == "/__main__.py":
                    # The module IS the package, so __package__ is the package
                    # itself rather than its parent.
                    pkg = name
                    spec_name = name + ".__main__"
                else:
                    pkg = parent
                    spec_name = name
                return cand, pkg, spec_name
        # A package with no __main__.py is a different error from a name that
        # is not there at all, and CPython words it separately.
        if _exists(base + "/" + leaf + "/__init__.py"):
            raise ImportError(
                "No module named %s.__main__; %r is a package and cannot be "
                "directly executed" % (name, name), name=name + ".__main__")
    raise ImportError("No module named %r" % (name,), name=name)


class _SimpleSpec:
    """Minimal ModuleSpec fallback when importlib.machinery is unavailable."""
    def __init__(self, name, origin, parent):
        self.name = name
        self.origin = origin
        self.loader = None
        self.parent = parent
        self.submodule_search_locations = None
        self.has_location = True


def _make_spec(spec_name, path, pkg):
    try:
        from importlib.machinery import ModuleSpec
        spec = ModuleSpec(spec_name, None, origin=path)
        spec.parent = pkg
        return spec
    except Exception:
        return _SimpleSpec(spec_name, path, pkg)


def run():
    """Execute the module named by sys.argv[0] in __main__'s namespace."""
    name = sys.argv[0]
    sys.audit("cpython.run_module", name)
    try:
        import runpy
    except ImportError:
        runpy = None
    if runpy is not None:
        # CPython sets sys.argv[0] = "-m" before runpy imports parent packages
        # so package __init__.py sees sys.argv[0] == "-m" (issue 8202).
        sys.argv[0] = "-m"
        runpy._run_module_as_main(name, alter_argv=True)
        return

    path, pkg, spec_name = _find(name)

    # sys.argv[0] becomes the module's own file, as CPython's does, so a
    # program that reports its own name reports something openable.
    sys.argv[0] = path

    with open(path, "rb") as f:
        src = f.read()
    code = compile(src, path, "exec", dont_inherit=True)

    main = sys.modules["__main__"]
    g = main.__dict__
    g["__file__"] = path
    g["__package__"] = pkg
    g["__spec__"] = _make_spec(spec_name, path, pkg)
    # __name__ is already "__main__" and __builtins__ is already there:
    # main.asm built this namespace before anything here ran.
    exec(code, g)


def run_path():
    """Execute a directory or zip archive containing __main__.py / __main__.pyc."""
    sys.audit("cpython.run_module", "__main__")
    path = sys.argv[0]
    if sys.path and sys.path[0] == "":
        sys.path[0] = path
    else:
        sys.path.insert(0, path)
    try:
        import runpy
    except ImportError:
        runpy = None
    if runpy is not None:
        runpy._run_module_as_main("__main__", alter_argv=False)
        return
    # Standalone fallback when runpy is unavailable
    cand = path + "/__main__.py"
    if not _exists(cand):
        sys.stderr.write(
            "%s: can't find '__main__' module in %r\n" % (sys.executable, path)
        )
        sys.exit(1)
    with open(cand, "rb") as f:
        src = f.read()
    code = compile(src, cand, "exec", dont_inherit=True)
    main = sys.modules["__main__"]
    g = main.__dict__
    g["__file__"] = cand
    g["__package__"] = ""
    g["__spec__"] = _make_spec("__main__", cand, "")
    exec(code, g)
