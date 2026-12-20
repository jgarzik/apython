# The tables and symbols the symtable module reports, in order.
import symtable

FLAGS = ("is_referenced", "is_parameter", "is_global", "is_declared_global", "is_local",
         "is_free", "is_imported", "is_assigned", "is_namespace", "is_nonlocal", "is_annotated")


def show(t, d=0):
    print("  " * d, t.get_type(), t.get_name(), t.get_lineno(), t.is_nested())
    for s in t.get_symbols():
        print("  " * d, " ", s.get_name(), [f[3:] for f in FLAGS if getattr(s, f)()])
    for c in t.get_children():
        show(c, d + 1)


for src in [
    "import a, b.c as d\na = 1\ndef f(x, y=a, *z, k=d, **w): x = 1",
    "def f():\n [g for x in y if (lambda: x)]\n def h(): return k, [k for k in z]\n k = 1",
    "class C:\n def f(self): return [super() for x in y]\n def g(self): return super().f, q",
    "class C:\n def __m(self): pass\n class __D: pass",
    "def f[T: int](a=1, *, b=2): pass",
    "def f[T](a): pass",
    "class C:\n def func[S, T](self, a: S = 'x', *b: T, **k): pass",
    "class C[T](T, k=T): x: T",
    "type X[T] = list[T]",
    "@p(q)\ndef f(a=r): pass\n@s\nclass C(t): pass",
    "try: a\nexcept b as c: d\nelse: e\nfinally: g",
    "if a: b\nelif c: d\nelse: e\nwhile f: g\nelse: h",
    "{a: b, c: d}\n{e: f for g in h}\ni(j, *k, l=m)\nn[o:p] = q",
    "def f():\n return ((last := i) for i in k if (u := i))",
    "for a[b] in c: d\nwith e as f, g as h: i",
]:
    print(repr(src))
    show(symtable.symtable(src, "f", "exec"))
for src in ["return", "def f(a, a): pass", "[(i := 1) for i in x]", "nonlocal x", "a b"]:
    try:
        symtable.symtable(src, "f", "exec")
        print("ok", src)
    except SyntaxError as e:
        print(e.msg, e.lineno, e.offset, e.text)
