# PEP 695 reserved type parameter name '__classdict__' (gh-128632, CPython 3.12.9+).

import sys

if sys.version_info >= (3, 12, 9):
    for src in (
        "class A[__classdict__]: pass",
        "def f[__classdict__](): pass",
        "type T[__classdict__] = tuple[__classdict__]",
        "def g[*__classdict__](): pass",
        "def h[**__classdict__](): pass",
    ):
        try:
            compile(src, "<test>", "exec")
        except SyntaxError as exc:
            assert (
                "reserved name '__classdict__' cannot be used for type parameter"
                in exc.msg
            ), (src, exc.msg)
        else:
            raise AssertionError(f"expected SyntaxError for: {src}")

    for name in ("__class__", "__classcell__", "__classdictcell__"):
        compile(f"class A:\n    class B[{name}]: pass\n", "<test>", "exec")

print("OK")
