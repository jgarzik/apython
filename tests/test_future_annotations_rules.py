# Differential tests for future statement offsets, PEP 563 annotation
# symtab isolation & forbidden expressions, variadic *args: *Ts spans,
# __debug__ assignment/deletion guards, and single-target annassign.

import sys

# 1. Future import error offsets point at the offending alias (3.12.5+ / apython)
future_cases = [
    ("unknown", "from __future__ import nested_scopes\nfrom __future__ import rested_snopes\n", 24),
    ("star", "from __future__ import *\n", 24),
    ("braces", "from __future__ import nested_scopes, braces\n", 39),
]
for label, src, want_off in future_cases:
    try:
        compile(src, "<test>", "exec")
        print(label, "NO_ERROR")
    except SyntaxError as e:
        if sys.implementation.name == "apython" or sys.version_info >= (3, 12, 5):
            assert e.offset == want_off, (label, e.offset, want_off)
        print(label, e.msg, e.lineno)

# 2. PEP 563: annotations do not create closure cells
ns = {}
exec(
    """
from __future__ import annotations
def foo():
    outer = 1
    def bar():
        inner: outer = 1
    return bar
""",
    ns,
)
foo = ns["foo"]
print("pep563_closure", foo().__closure__, foo.__code__.co_cellvars, foo().__code__.co_freevars)

# 3. PEP 563: variadic *args: *c annotation span
ns2 = {}
exec(
    """
from __future__ import annotations
def f(*args: *c): pass
""",
    ns2,
)
print("variadic_ann", ns2["f"].__annotations__)

# 4. PEP 563: yield / await / := forbidden inside annotations
for label, snippet in [
    ("yield", "test: (yield)"),
    ("yield_from", "test[0]: (yield from x)"),
    ("await_ret", "def t() -> (await y): pass"),
    ("walrus_ret", "async def t() -> f((a := b)): pass"),
    ("walrus_fstr", "test: f'{(x := 10):=10}'"),
]:
    try:
        compile("from __future__ import annotations\n" + snippet + "\n", "<test>", "exec")
        print("forbid_" + label, "NO_ERROR")
    except SyntaxError as e:
        print("forbid_" + label, e.msg)

# 5. __debug__ and complex annassign targets
for label, src in [
    ("dbg_assign", "__debug__ = 1"),
    ("dbg_del", "del __debug__"),
    ("dbg_attr_assign", "object.__debug__ = 1"),
    ("dbg_attr_ann", "from __future__ import annotations\nobject.__debug__: int"),
    ("dbg_attr_del_ok", "del object.__debug__"),
    ("dbg_param", "def f(__debug__): pass"),
    ("dbg_def", "def __debug__(): pass"),
    ("dbg_class", "class __debug__: pass"),
    ("dbg_import", "import os as __debug__"),
    ("dbg_except", "try:\n  pass\nexcept Exception as __debug__:\n  pass"),
    ("dbg_walrus", "(__debug__ := 1)"),
    ("ann_tuple", "def f():\n  x, y: int\n"),
    ("ann_list", "[x]: int"),
]:
    try:
        compile(src, "<test>", "exec")
        print(label, "OK")
    except SyntaxError as e:
        print(label, e.msg)

# 6. __debug__ is folded to a compile-time constant (ignores builtins mutation)
import builtins
_prev_debug = builtins.__debug__
setattr(builtins, "__debug__", "mutated")
print("debug_const", __debug__ is _prev_debug)
setattr(builtins, "__debug__", _prev_debug)
