"""Differential test: compound statements are rejected in simple_stmts contexts.

Both after a semicolon (`x = 1; class A: pass`) and in a single-line suite
(`if True: class A: pass`), Python's grammar only permits simple statements.
Soft keywords used as simple statements (`match = 2`, `match(1)`,
`type T = int`) must remain valid.
"""

CASES = [
    # Rejected: compound statement after ';'
    "import sys; class I(int): pass",
    "x = 1; def f(): pass",
    "x = 1; async def f(): pass",
    "x = 1; if True: pass",
    "x = 1; for i in [1]: pass",
    "x = 1; while False: pass",
    "x = 1; try: pass\nexcept: pass",
    "x = 1; with x: pass",
    "x = 1; @d\ndef f(): pass",
    "x = 1; match 1:\n case 1: pass",
    # Rejected: compound statement in a single-line suite
    "if True: class A: pass",
    "if True: def f(): pass",
    "if True: if False: pass",
    "def f(): for i in [1]: pass",
    "if True: match 1:\n case 1: pass",
    # Accepted: simple statements including soft keywords
    "x = 1; y = 2;",
    "x = 1; match = 2",
    "x = 1; match(1)",
    "x = 1; type T = int",
    "if True: x = 1; y = 2",
    "if True: match = 2",
    "if True: type T = int",
]

for src in CASES:
    try:
        compile(src, "<t>", "exec")
        print("OK ", repr(src))
    except SyntaxError as e:
        print("ERR", repr(src), type(e).__name__, e.msg)
