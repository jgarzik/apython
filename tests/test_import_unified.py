"""Differential tests for unified __import__ and IMPORT_NAME semantics."""

import builtins
import sys
import types
import warnings


class MyIndex:
    def __init__(self, v):
        self.v = v

    def __index__(self):
        return self.v


def expect_exc(exc_type, fn, *args, **kwargs):
    try:
        fn(*args, **kwargs)
    except exc_type as e:
        return type(e).__name__, str(e)
    raise AssertionError(f"expected {exc_type.__name__}")


# 1. Argument validation
print("neg level:", expect_exc(ValueError, __import__, "sys", None, None, (), -1))
print("empty name:", expect_exc(ValueError, __import__, "", None, None, (), 0))
print("index level:", __import__("sys", None, None, (), MyIndex(0)) is sys)
print("bad name:", expect_exc(TypeError, __import__, 123))

# 2. Relative resolution errors and precedence
print("omitted globals:", expect_exc(KeyError, __import__, "x", level=1))
print("none globals:", expect_exc(TypeError, __import__, "x", None, None, (), 1))
print("bad globals:", expect_exc(TypeError, __import__, "x", 42, None, (), 1))
print("bad pkg:", expect_exc(TypeError, __import__, "x", {"__package__": 1}, None, (), 1))
print("empty pkg:", expect_exc(ImportError, __import__, "x", {"__package__": ""}, None, (), 1))
print("beyond top:", expect_exc(ImportError, __import__, "x", {"__package__": "a"}, None, (), 2))

# Build synthetic in-memory package hierarchy in sys.modules
pkg = types.ModuleType("synpkg")
pkg.__path__ = []
sub = types.ModuleType("synpkg.sub")
sub.__path__ = []
leaf = types.ModuleType("synpkg.sub.leaf")
leaf.VAL = 42
sub.leaf = leaf
pkg.sub = sub
sys.modules["synpkg"] = pkg
sys.modules["synpkg.sub"] = sub
sys.modules["synpkg.sub.leaf"] = leaf

try:
    # 3. Relative __import__ with __package__, __spec__, and __name__/__path__
    g_pkg = {"__package__": "synpkg.sub"}
    m1 = __import__("leaf", g_pkg, None, ("VAL",), 1)
    print("rel fromlist:", m1 is leaf)

    # Empty fromlist with dotted relative name returns intermediate package
    m2 = __import__("sub.leaf", {"__package__": "synpkg"}, None, (), 1)
    print("rel empty fromlist dotted:", m2 is sub)

    m3 = __import__("", {"__package__": "synpkg.sub"}, None, (), 1)
    print("rel empty name:", m3 is sub)

    m4 = __import__("", {"__package__": "synpkg.sub"}, None, (), 2)
    print("rel parent:", m4 is pkg)

    # Spec fallback when __package__ is None
    spec = types.SimpleNamespace(parent="synpkg.sub")
    m5 = __import__("leaf", {"__package__": None, "__spec__": spec}, None, ("VAL",), 1)
    print("spec fallback:", m5 is leaf)

    # DeprecationWarning when __package__ != __spec__.parent
    with warnings.catch_warnings(record=True) as rec:
        warnings.simplefilter("always")
        m6 = __import__(
            "leaf",
            {"__package__": "synpkg.sub", "__spec__": types.SimpleNamespace(parent="other")},
            None,
            ("VAL",),
            1,
        )
    print("pkg/spec warn:", m6 is leaf, [w.category.__name__ for w in rec])

    # ImportWarning when falling back to __name__/__path__
    with warnings.catch_warnings(record=True) as rec:
        warnings.simplefilter("always")
        m7 = __import__("leaf", {"__name__": "synpkg.sub.mod"}, None, ("VAL",), 1)
    print("name fallback warn:", m7 is leaf, [w.category.__name__ for w in rec])

    # 4. fromlist handling: non-str error, blocked submodule, '*'
    print("bad fromlist item:", expect_exc(TypeError, __import__, "synpkg", None, None, (123,), 0)[0])
    sys.modules["synpkg.blocked"] = None
    try:
        print("blocked fromlist:", expect_exc(ModuleNotFoundError, __import__, "synpkg", None, None, ("blocked",), 0)[0])
    finally:
        sys.modules.pop("synpkg.blocked", None)

    pkg.__all__ = ["sub"]
    m_star = __import__("synpkg", None, None, ("*",), 0)
    print("star fromlist:", m_star is pkg)
    pkg.__all__ = [123]
    print("bad __all__ item:", expect_exc(TypeError, __import__, "synpkg", None, None, ("*",), 0)[0])

    # 5. Overriding builtins.__import__ is honored by IMPORT_NAME
    calls = []
    orig = builtins.__import__

    def fake_import(name, globals=None, locals=None, fromlist=(), level=0):
        calls.append((name, isinstance(globals, dict), fromlist, level))
        return "custom_result"

    builtins.__import__ = fake_import
    try:
        import anything_at_all
        print("override result:", anything_at_all, calls)
    finally:
        builtins.__import__ = orig
finally:
    for k in ("synpkg", "synpkg.sub", "synpkg.sub.leaf"):
        sys.modules.pop(k, None)
