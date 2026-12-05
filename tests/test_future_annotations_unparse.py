from __future__ import annotations

# Regression tests for PEP 563 AST annotation unparsing.

class C:
    a: list["Forward"]
    b: u"unicode_str"
    c: tuple[int, ...]
    d: 1e1000
    e: 3 + 1e1000j
    f: f"{x=!r}"
    g: f"{x=:.2f}"
    h: lambda a, /, b=1, *, c=2, **kw: a + b + c
    i: 1 .real
    j: [x for x in (a if b else c)]
    k: slice[1:2, *Ts]
    __priv: int

def fn(x: "str", y: tuple[()] = ()) -> list["C"]:
    pass

for k, v in C.__annotations__.items():
    print(k, repr(v))
print("fn:", fn.__annotations__)
