# Regression test: parser SyntaxError messages for None/True/False/ellipsis
# targets, for/with target nouns, import-from hint, trailing comma in from-import,
# unparenthesized multiple except types, and invalid double-star subscript.
cases = [
    "None = 1",
    "True = 1",
    "False = 1",
    "... = 1",
    "(True := 1)",
    "(a, True, c) = (1, 2, 3)",
    "for a() in b: pass",
    "for (a, b()) in b: pass",
    "with a as b(): pass",
    "with a as (b, c()): pass",
    "import a from b",
    "import a, b from c",
    "from t import x,",
    "try:\n    pass\nexcept A, B:\n    pass",
    "try:\n    pass\nexcept* A, B:\n    pass",
    "A[**b]",
    "lambda *b, *d: None",
    "def f(*b, *d): pass",
    "def f(*, *d): pass",
    "class C(x for x in L):\n    pass",
    "class C((x for x in L)):\n    pass",
    "f(__debug__=1)",
]

for src in cases:
    try:
        compile(src, "<test>", "exec")
        print(repr(src), "-> NO_ERROR")
    except SyntaxError as e:
        print(repr(src), "->", e.msg)
