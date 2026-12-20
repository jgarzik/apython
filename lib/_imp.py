"""_imp - the import system's own primitives.

CPython's _imp is a C module, and importlib's bootstrap is written against
it: acquire_lock and release_lock around the import machinery, is_builtin and
create_builtin for the modules the interpreter carries inside it, is_frozen,
find_frozen, get_frozen_object, and init_frozen for the modules embedded as
marshalled code objects, create_dynamic for extension modules, and source_hash
for a hash-based .pyc.
"""

import sys as _sys
import _impcore

# The global import lock importlib takes around its own bookkeeping.  Backed by
# native built-ins in _impcore so stepping through imports in bdb/settrace does
# not enter Python lock frames and os.fork() acquires/re-initializes the lock
# with CPython's nested recursion semantics.
acquire_lock = _impcore.acquire_lock
release_lock = _impcore.release_lock
lock_held = _impcore.lock_held

_CodeType = type((lambda: None).__code__)


def _index(value):
    if isinstance(value, int):
        return value
    index = getattr(type(value), "__index__", None)
    if index is None:
        raise TypeError("'%s' object cannot be interpreted as an integer"
                        % type(value).__name__)
    return index(value)


# The two the interpreter wires up itself rather than through the module
# table's creator function.  CPython marks the same pair with a NULL initfunc
# in PyImport_Inittab, and is_builtin answers -1 for those: in the table, but
# not something create_builtin can make.
_ALREADY_MADE = ("sys", "builtins")


def is_builtin(name):
    """1 for a module the interpreter can create, -1 for one it already made,
    0 for anything else.

    CPython's three-valued answer, and the middle one is not about __main__:
    it means "in the table, with no initfunc", which is `sys` and `builtins`.
    """
    if not isinstance(name, str):
        raise TypeError("is_builtin() argument must be str, not "
                        + type(name).__name__)
    if name in _ALREADY_MADE:
        return -1
    return 1 if name in _sys.builtin_module_names else 0


def create_builtin(spec):
    """The module object for a builtin, already initialised.

    Made by the interpreter's own loader, never by importlib: this is where
    importlib's BuiltinImporter ends up, so going through `__import__` would
    come straight back here.  Asking twice gives the same object, which is
    what CPython's does too.
    """
    name = spec.name
    if name in _sys.modules:
        return _sys.modules[name]
    mod = _impcore.create_builtin(name)
    if getattr(mod, "__loader__", None) is not None:
        fresh = type(mod)(name)
        fresh.__dict__.update(mod.__dict__)
        fresh.__loader__ = None
        fresh.__spec__ = None
        fresh.__package__ = None
        return fresh
    return mod


def exec_builtin(mod):
    """A builtin has no separate exec step: create_builtin finished it."""
    return 0


# ---------------------------------------------------------------------------
# Frozen modules.  Embedded as marshalled code objects in frozen_tables.asm
# and queried through _impcore.
# ---------------------------------------------------------------------------

def is_frozen(name):
    if not isinstance(name, str):
        raise TypeError(
            "is_frozen() argument must be str, not %s" % type(name).__name__
        )
    return _impcore.find_frozen(name, False) is not None


def find_frozen(name, *, withdata=False):
    if not isinstance(name, str):
        raise TypeError(
            "find_frozen() argument 'name' must be str, not %s"
            % type(name).__name__
        )
    info = _impcore.find_frozen(name, bool(withdata))
    if info is None:
        return None
    raw, is_pkg, origname = info
    if withdata:
        return (memoryview(raw), is_pkg, origname)
    return (None, is_pkg, origname)


def get_frozen_object(name, data=None):
    if not isinstance(name, str):
        raise TypeError(
            "get_frozen_object() argument 1 must be str, not %s"
            % type(name).__name__
        )
    if data is None:
        info = _impcore.find_frozen(name, True)
        if info is None:
            raise ImportError(
                "No such frozen object named %r" % (name,), name=name
            )
        raw = info[0]
    else:
        try:
            mv = memoryview(data)
        except TypeError:
            raise TypeError(
                "get_frozen_object() argument 2 must be bytes, not %s"
                % type(data).__name__
            ) from None
        try:
            raw = mv.tobytes()
        finally:
            mv.release()
    if not raw:
        raise ImportError("Frozen object named %r is invalid" % (name,), name=name)
    import marshal
    try:
        co = marshal.loads(raw)
    except Exception:
        raise ImportError(
            "Frozen object named %r is invalid" % (name,), name=name
        ) from None
    if not isinstance(co, type((lambda: 0).__code__)):
        raise TypeError("frozen object %r is not a code object" % (name,))
    return co


def init_frozen(name):
    if not isinstance(name, str):
        raise TypeError(
            "init_frozen() argument must be str, not %s" % type(name).__name__
        )
    info = _impcore.find_frozen(name, True)
    if info is None:
        return None
    raw, is_pkg, origname = info
    if not raw:
        raise ImportError("Frozen object named %r is invalid" % (name,), name=name)
    import marshal
    co = marshal.loads(raw)
    mod = _sys.modules.get(name)
    if mod is None:
        mod = type(_sys)(name)
        _sys.modules[name] = mod
    if origname is not None:
        mod.__origname__ = origname
    if is_pkg:
        mod.__path__ = []
    exec(co, mod.__dict__)
    return _sys.modules[name]


def is_frozen_package(name):
    if not isinstance(name, str):
        raise TypeError(
            "is_frozen_package() argument must be str, not %s"
            % type(name).__name__
        )
    info = _impcore.find_frozen(name, False)
    if info is None:
        raise ImportError("No such frozen object named %r" % (name,), name=name)
    return bool(info[1])


def _frozen_module_names():
    return _impcore.frozen_module_names()


def _override_frozen_modules_for_tests(override):
    return _impcore.override_frozen_modules(override)


# ---------------------------------------------------------------------------
# Extension modules.  There is no dynamic loader here, so the suffix list is
# empty -- which is what makes FileFinder skip the extension hook entirely
# rather than try it and fail.
# ---------------------------------------------------------------------------

def extension_suffixes():
    """Empty, which is what makes FileFinder skip the extension hook.

    CPython answers ['.cpython-312-x86_64-linux-gnu.so', '.abi3.so', '.so'];
    there is no dynamic loader here, so offering a suffix would only make the
    finder try one and fail.
    """
    return []


def create_dynamic(spec, file=None):
    name = spec.name
    origin = spec.origin
    if (isinstance(name, str) and "\x00" in name) or (
        isinstance(origin, str) and "\x00" in origin
    ) or (isinstance(origin, bytes) and b"\x00" in origin):
        raise ValueError("embedded null character")
    raise ImportError("dynamic modules are not supported", name=name)


def exec_dynamic(mod):
    raise ImportError("dynamic modules are not supported")


def _override_multi_interp_extensions_check(override):
    _index(override)
    return 0


# ---------------------------------------------------------------------------
# .pyc support
# ---------------------------------------------------------------------------

# "default", "always" or "never", from -X pycache_prefix.  An attribute in
# CPython too, not a function.  Nothing here sets it, so the default applies:
# a hash-based .pyc marked "checked" is verified, an unchecked one is trusted.
check_hash_based_pycs = "default"


def source_hash(key, source):
    """The 8-byte hash a hash-based .pyc carries.

    CPython uses SipHash with the key from the .pyc's magic; the algorithm
    has to match its own, because the value is written into a file that
    another interpreter may read.  This is siphash13, which is what CPython
    3.11+ uses for it.
    """
    key = _index(key)
    if isinstance(source, str):
        raise TypeError("a bytes-like object is required, not 'str'")
    return _siphash13(key & _MASK, 0, bytes(source)).to_bytes(8, "little")


def _fix_co_filename(code, path):
    """Rewrite co_filename in place, through every nested code object.

    A .pyc records the path it was compiled under; when the source has moved
    since, or was compiled under a relative name, the loader calls this so
    that tracebacks name the file where it is.
    """
    if type(code) is not _CodeType:
        raise TypeError("_fix_co_filename() argument 1 must be code, not "
                        + type(code).__name__)
    if not isinstance(path, str):
        raise TypeError("_fix_co_filename() argument 2 must be str, not "
                        + type(path).__name__)
    _impcore.fix_co_filename(code, path)


_MASK = (1 << 64) - 1


def _rotl(x, b):
    return ((x << b) | (x >> (64 - b))) & _MASK


def _sipround(v0, v1, v2, v3):
    """CPython's SINGLE_ROUND: two half-rounds, the second over (v2, v1, v0, v3).

    The published algorithm's round is written the other way about, and the
    two are not the same permutation -- so this follows pyhash.c line for
    line, because the number it produces goes into a .pyc another interpreter
    reads.
    """
    # HALF_ROUND(v0, v1, v2, v3, 13, 16)
    v0 = (v0 + v1) & _MASK
    v2 = (v2 + v3) & _MASK
    v1 = _rotl(v1, 13) ^ v0
    v3 = _rotl(v3, 16) ^ v2
    v0 = _rotl(v0, 32)
    # HALF_ROUND(v2, v1, v0, v3, 17, 21)
    v2 = (v2 + v1) & _MASK
    v0 = (v0 + v3) & _MASK
    v1 = _rotl(v1, 17) ^ v2
    v3 = _rotl(v3, 21) ^ v0
    v2 = _rotl(v2, 32)
    return v0, v1, v2, v3


def _siphash13(k0, k1, data):
    """CPython's siphash13: one round per block, three at the end.

    The result folds as (v0 ^ v1) ^ (v2 ^ v3), which pyhash.c marks
    "modified" -- the published algorithm xors all four together.  The
    difference matters, because the value goes into a .pyc another
    interpreter reads.
    """
    b = (len(data) << 56) & _MASK
    v0 = k0 ^ 0x736F6D6570736575
    v1 = k1 ^ 0x646F72616E646F6D
    v2 = k0 ^ 0x6C7967656E657261
    v3 = k1 ^ 0x7465646279746573

    n = len(data)
    full = n - (n % 8)
    for i in range(0, full, 8):
        m = int.from_bytes(data[i:i + 8], "little")
        v3 ^= m
        v0, v1, v2, v3 = _sipround(v0, v1, v2, v3)
        v0 ^= m

    b |= int.from_bytes(data[full:] + b"\0" * (8 - (n - full)), "little")
    v3 ^= b
    v0, v1, v2, v3 = _sipround(v0, v1, v2, v3)
    v0 ^= b

    v2 ^= 0xFF
    for _ in range(3):
        v0, v1, v2, v3 = _sipround(v0, v1, v2, v3)
    return ((v0 ^ v1) ^ (v2 ^ v3)) & _MASK

_impcore._as_builtins(globals())
