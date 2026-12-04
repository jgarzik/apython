# Differential tests for symtab scoping rules, declaration checks, and
# sorted co_cellvars / co_freevars ordering.

# 1. Alphabetical ordering of co_freevars and non-parameter co_cellvars
def outer(z, a):
    y = 1
    b = 2
    local_only = 3

    def inner():
        return z, a, y, b

    return (
        outer.__code__.co_varnames,
        outer.__code__.co_cellvars,
        inner.__code__.co_freevars,
        inner(),
    )


print("order", outer(10, 20))

# 2. Nested `global` propagates to module scope under separate globals/locals
g_ns = {}
l_ns = {}
exec(
    """
def f():
    y = 1
    def g():
        global y
        return y
    def h():
        return y + 1
    return g, h
y = 9
g, h = f()
res = (g(), h())
""",
    g_ns,
    l_ns,
)
print("nested_global", l_ns["res"], "y" in g_ns, "y" in l_ns)

# 3. global / nonlocal / import * SyntaxError checks
cases = [
    ("assign_before_global", "def f():\n    a = 1\n    global a\n"),
    ("use_before_global", "def f():\n    print(x)\n    global x\n"),
    ("param_and_global", "def f(a):\n    global a\n"),
    ("annot_before_global", "def f():\n    a: int\n    global a\n"),
    ("global_before_annot", "def f():\n    global a\n    a: int\n"),
    ("assign_before_nonlocal", "def f():\n    a = 1\n    nonlocal a\n"),
    ("use_before_nonlocal", "def f():\n    print(x)\n    nonlocal x\n"),
    ("annot_before_nonlocal", "def f():\n    a: int\n    nonlocal a\n"),
    ("nonlocal_before_annot", "def f():\n    nonlocal a\n    a: int\n"),
    ("global_then_nonlocal", "def f():\n    global x\n    nonlocal x\n"),
    ("nonlocal_then_global", "def f():\n    nonlocal x\n    global x\n"),
    ("star_in_func", "def f():\n    from sys import *\n"),
    ("star_in_class", "class C:\n    from sys import *\n"),
    ("mod_assign_before_global", "a = 1\nglobal a\n"),
    ("mod_annot_before_global", "a: int\nglobal a\n"),
    ("mod_global_before_annot_ok", "global a\na: int\n"),
]
for label, src in cases:
    try:
        compile(src, "<test>", "exec")
        print(label, "OK")
    except SyntaxError as e:
        print(label, e.msg, e.lineno, e.offset)

# 4. Source-order symtab traversal for try/finally and with.
compile("def f():\n    try:\n        global X\n        X = 1\n    finally:\n        X = None\n", "<test>", "exec")
print("try_global_finally_ok")
try:
    compile("def f(cm):\n    with cm as x:\n        global x\n", "<test>", "exec")
    print("with_global_unexpected")
except SyntaxError as e:
    print("with_global_err", e.msg)
