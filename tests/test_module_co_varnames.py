"""Regression test: module and class code objects must not list globals/attrs in co_varnames."""

cases = [
    ("mod", "x = 1\ny = x + 2\n"),
    ("mod_comp", "x = [i for i in range(3)]\n"),
    ("cls", "class C:\n    a = 1\n    b = a\n"),
    ("cls_super", "class C:\n    def m(self): return super()\n"),
    ("fn", "def f(a):\n    b = a\n"),
]

for label, src in cases:
    c = compile(src, "<t>", "exec")
    print(label, "mod:", c.co_varnames, c.co_nlocals, c.co_freevars, c.co_cellvars)
    for k in c.co_consts:
        if hasattr(k, "co_varnames"):
            print(" ", k.co_name, ":", k.co_varnames, k.co_nlocals, k.co_freevars, k.co_cellvars)

c_cls_comp = compile("class C:\n    a = [i for i in range(3)]\n", "<t>", "exec")
assert c_cls_comp.co_varnames == () and c_cls_comp.co_nlocals == 0
cls_code = [k for k in c_cls_comp.co_consts if hasattr(k, "co_varnames")][0]
assert "a" not in cls_code.co_varnames and "i" in cls_code.co_varnames
print("cls_comp ok")
