"""_importlib_bootstrap - CPython's import system, installed at startup.

The name is not arbitrary: warnings skips a frame whose filename contains
both "importlib" and "_bootstrap" when it applies stacklevel, as importlib's
own are skipped, and this module's frame sits between every import
statement and _bootstrap's.

CPython runs `import` through importlib: the C half resolves the name and
checks sys.modules, and a miss calls importlib._bootstrap._find_and_load,
which walks sys.meta_path.  This module is what main runs before `site` to
make apython do the same -- what pylifecycle.c's init_importlib and
init_importlib_external do in CPython:

  * importlib._bootstrap, under its frozen name _frozen_importlib, and
    _install(), which puts BuiltinImporter and FrozenImporter on
    sys.meta_path and gives every module already loaded its __spec__;
  * importlib._bootstrap_external, and _install_external_importers(), which
    adds PathFinder and the FileFinder path hook;
  * zipimport's hook ahead of it, as CPython puts it.

From then on the interpreter's import (src/import.asm, import_find_and_load)
calls _find_and_load below on every sys.modules miss.  Until this module has
finished loading it uses its own loader instead -- which is how the modules
above are loaded at all.

_find_and_load strips importlib's own frames from the traceback of whatever
it raises, as CPython's remove_importlib_frames does in C: every one of them
for an ImportError, and otherwise each run of them that ends in
_call_with_frames_removed -- the frames between an `import` statement and
the module body that raised.
"""

import sys
import _imp

_bootstrap = _imp.init_frozen("_frozen_importlib")
# Any frozen stdlib module loaded before importlib bootstrap (e.g. codecs during
# PEP 263 decoding or modules pulled in by a compile-time SyntaxWarning) was
# loaded from disk without FrozenImporter metadata. Park them across _install()
# so _setup() does not run FrozenImporter._fix_up_module() on them, then restore
# them and attach PathFinder specs below.
_pre_frozen = {}
for _pre_fz in list(sys.modules):
    if _pre_fz != "_frozen_importlib" and _imp.is_frozen(_pre_fz):
        _pre_fz_mod = sys.modules[_pre_fz]
        if not hasattr(_pre_fz_mod, "__origname__") and getattr(_pre_fz_mod, "__spec__", None) is None:
            _pre_frozen[_pre_fz] = sys.modules.pop(_pre_fz)
del _pre_fz
_bootstrap._install(sys, _imp)
if _pre_frozen:
    sys.modules.update(_pre_frozen)
_bootstrap_external = _bootstrap._find_and_load(
    "_frozen_importlib_external", __import__
)
_bootstrap._install_external_importers()

_zipimport = _bootstrap._find_and_load("zipimport", __import__)
sys.path_hooks.insert(0, _zipimport.zipimporter)
sys.path_importer_cache.clear()
del _zipimport


def _norm_abspath(path):
    """Normalize a relative path against cwd without importing os/posixpath."""
    if not path.startswith("/"):
        import posix
        path = posix.getcwd() + "/" + path
    parts = []
    for comp in path.split("/"):
        if not comp or comp == ".":
            continue
        if comp == "..":
            if parts:
                parts.pop()
        else:
            parts.append(comp)
    return "/" + "/".join(parts)


# Populate __spec__ on modules loaded pre-bootstrap before PathFinder existed
# (_io, importlib, abc, warnings, zipimport, and any parked _pre_frozen modules).
_pre_spec = None
for _pre_name in ("_io", "importlib", "abc", "warnings", "zipimport") + tuple(_pre_frozen):
    _pre_mod = sys.modules.get(_pre_name)
    if _pre_mod is not None and getattr(_pre_mod, "__spec__", None) is None:
        _pre_spec = _bootstrap_external.PathFinder.find_spec(_pre_name)
        if _pre_spec is not None:
            _bootstrap._init_module_attrs(_pre_spec, _pre_mod)
del _pre_name, _pre_mod, _pre_spec, _pre_frozen

# Populate __main__.__loader__ (and absolutize script __main__.__file__) to
# match CPython's startup metadata across -c, stdin, .py, and .pyc runs.
_main_mod = sys.modules.get("__main__")
if _main_mod is not None and not hasattr(_main_mod, "__loader__"):
    _main_file = getattr(_main_mod, "__file__", None)
    if _main_file is not None and _main_file != "<stdin>":
        if not _main_file.startswith("/"):
            _main_file = _norm_abspath(_main_file)
            _main_mod.__file__ = _main_file
        if _main_file.endswith((".pyc", ".pyo")):
            _main_mod.__loader__ = _bootstrap_external.SourcelessFileLoader(
                "__main__", _main_file
            )
        else:
            _main_mod.__loader__ = _bootstrap_external.SourceFileLoader(
                "__main__", _main_file
            )
    else:
        _main_mod.__loader__ = _bootstrap.BuiltinImporter
del _main_mod

_find_and_load_unwrapped = _bootstrap._find_and_load
_import = __import__

# Frames in these files are importlib's.  This file is one of them: its own
# frame sits between the import statement and _bootstrap's.
# Use a synthetic '<frozen ...>' co_filename (matching CPython's frozen
# importlib._bootstrap) so frame walkers checking os.path.exists(co_filename)
# skip these bridge frames, while preserving both "importlib" and "_bootstrap"
# in the filename for warnings stacklevel filtering.
_SELF_FILE = "<frozen importlib._bootstrap_apython>"
_IMPORTLIB_FILES = frozenset((
    _bootstrap._find_and_load.__code__.co_filename,
    _bootstrap_external.PathFinder.find_spec.__code__.co_filename,
    _SELF_FILE,
))


def _remove_importlib_frames(exc):
    always = isinstance(exc, ImportError)
    head = exc.__traceback__
    kept = []                   # the tracebacks that stay, in order
    chunk = []                  # a run of importlib frames not yet decided
    tb = head
    while tb is not None:
        code = tb.tb_frame.f_code
        if code.co_filename == _SELF_FILE:
            # This module stands in for CPython's C import.c wrapper, which
            # never appears in Python tracebacks (even on importlib bugs).
            tb = tb.tb_next
            continue
        if code.co_filename in _IMPORTLIB_FILES:
            chunk.append(tb)
            if always or code.co_name == "_call_with_frames_removed":
                chunk = []      # the run so far is dropped
        else:
            kept.extend(chunk)
            chunk = []
            kept.append(tb)
        tb = tb.tb_next
    kept.extend(chunk)
    if len(kept) == 0:
        exc.__traceback__ = None
        return
    for a, b in zip(kept, kept[1:]):
        a.tb_next = b
    kept[-1].tb_next = None
    if kept[0] is not head:
        exc.__traceback__ = kept[0]


def _find_and_load(name):
    try:
        sys.audit(
            "import",
            name,
            None,
            getattr(sys, "path", None),
            getattr(sys, "meta_path", None),
            getattr(sys, "path_hooks", None),
        )
        return _find_and_load_unwrapped(name, _import)
    except BaseException as exc:
        _remove_importlib_frames(exc)
        raise


def _emit_import_warning(msg, category):
    w = sys.modules.get("_warnings") or sys.modules.get("warnings")
    if w is None:
        try:
            import _warnings as w
        except ImportError:
            return
    w.warn(msg, category, stacklevel=3)


def _resolve_relative(name, globals_, level):
    """Resolve a relative module name against caller globals (CPython resolve_name)."""
    try:
        package = globals_.get("__package__")
        spec = globals_.get("__spec__")
        if package is not None:
            if not isinstance(package, str):
                raise TypeError("package must be a string")
            if spec is not None:
                parent = spec.parent
                if package != parent:
                    _emit_import_warning(
                        "__package__ != __spec__.parent",
                        DeprecationWarning,
                    )
        elif spec is not None:
            package = spec.parent
            if not isinstance(package, str):
                raise TypeError("__spec__.parent must be a string")
        else:
            _emit_import_warning(
                "can't resolve package from __spec__ or __package__, "
                "falling back on __name__ and __path__",
                ImportWarning,
            )
            if "__name__" not in globals_:
                raise KeyError("'__name__' not in globals")
            package = globals_["__name__"]
            if not isinstance(package, str):
                raise TypeError("__name__ must be a string")
            if "__path__" not in globals_:
                dot = package.rfind(".")
                if dot == -1:
                    raise ImportError(
                        "attempted relative import with no known parent package"
                    )
                package = package[:dot]

        if not package:
            raise ImportError(
                "attempted relative import with no known parent package"
            )
        last_dot = len(package)
        for _ in range(1, level):
            last_dot = package.rfind(".", 0, last_dot)
            if last_dot == -1:
                raise ImportError(
                    "attempted relative import beyond top-level package"
                )
        base = package[:last_dot]
        if not name:
            return base
        return base + "." + name
    except BaseException as exc:
        _remove_importlib_frames(exc)
        raise


def _handle_fromlist(module, fromlist):
    """Ensure submodules named in fromlist are imported (CPython _handle_fromlist)."""
    try:
        return _bootstrap._handle_fromlist(module, fromlist, _import)
    except BaseException as exc:
        _remove_importlib_frames(exc)
        raise


def _ensure_initialized(name):
    """Wait until `name`, found in sys.modules, has finished importing.

    A module is put in sys.modules before its body runs.  If another thread
    is still running that body, take and release the module's import lock,
    which that thread holds until it is done -- CPython's
    import_ensure_initialized.  The interpreter calls this on a sys.modules
    hit once a second thread exists.
    """
    module = sys.modules.get(name)
    spec = getattr(module, "__spec__", None)
    if spec is not None and getattr(spec, "_initializing", False):
        _bootstrap._lock_unlock_module(name)


_NEEDS_LOADING = object()


def _import_submodule(module, name):
    """The submodule `name` of `module` for IMPORT_FROM and `import *`, or None.

    What CPython's _handle_fromlist and import_from do between them: a
    submodule already in sys.modules is the answer; otherwise only a package
    can have one, and importing it may fail with exactly "no such
    submodule", which means absent -- anything else it raises is the
    caller's to see.
    """
    try:
        pkgname = module.__name__
    except AttributeError:
        return None
    if not isinstance(pkgname, str):
        return None
    fullname = pkgname + "." + name
    found = sys.modules.get(fullname)
    if found is not None:
        return found
    if not hasattr(module, "__path__"):
        return None
    try:
        _find_and_load_unwrapped(fullname, _import)
    except ModuleNotFoundError as exc:
        if (exc.name == fullname and
                sys.modules.get(fullname, _NEEDS_LOADING) is not None):
            return None
        _remove_importlib_frames(exc)
        raise
    except BaseException as exc:
        _remove_importlib_frames(exc)
        raise
    return sys.modules.get(fullname)


for _fn in (
    _remove_importlib_frames,
    _find_and_load,
    _emit_import_warning,
    _resolve_relative,
    _handle_fromlist,
    _ensure_initialized,
    _import_submodule,
):
    _fn.__code__ = _fn.__code__.replace(co_filename=_SELF_FILE)
del _fn

# Its frames are importlib's, and a debugger asks whose a frame is by the
# module __name__ in its globals: bdb's skip patterns ("importlib*") pass
# over importlib._bootstrap's frames and must pass over these too.  Set last,
# so that the import of this module itself is unaffected; sys.modules keeps
# it under its own name.
__name__ = "importlib._bootstrap_apython"
