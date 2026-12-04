# Differential test for TabError, unmatched/mismatched/unclosed brackets,
# SyntaxError offsets (genexp, kwarg, dict=, for-target, numerics), del targets,
# missed-comma subscript warnings, yield-in-call/tuple, and non-UTF-8 file error.

import warnings


def check_err(src, mode="exec"):
    try:
        compile(src, "<test>", mode)
        return ("OK",)
    except SyntaxError as e:
        return (type(e).__name__, e.msg, e.lineno, e.offset, e.end_offset)


# 1. TabError on mixed tabs/spaces.
for s in (
    "try:\n\t1/0\n    \t1/0\nfinally:\n pass\n",
    "if True:\n        print()\n\texec 'mixed'\n",
):
    r = check_err(s)
    print("TABERR", r[0], r[1])

# Valid tabs-only and spaces-then-tab nested indent.
compile("if True:\n\tx = 1\n", "<t>", "exec")
compile("if True:\n    if True:\n    \tx = 1\n", "<t>", "exec")
print("TAB_VALID_OK")

# 2. Unmatched, mismatched, and unclosed brackets.
for s in (")1 + 2", "]1 + 2", "}1 + 2", "a = ( 1, 2, 3\nb=3", "[interesting\nfoo()\n",
          "match y:\n case e(e=v,v,"):
    r = check_err(s)
    print("BRACKET", repr(s), r[0], r[1], r[2], r[3])

r = check_err("func(\n    a=[\n    b=2,\n)\n")
print("MISMATCH_PAREN", r[0], "parenthesis ')' does not match opening parenthesis '['" in r[1])

# 3. SyntaxError offsets: except/except*, genexp in call, expr=val in call,
#    dict '=', for-target, numeric literals, f-string comma hint.
for s in (
    "try: pass\nexcept ValueError: pass\nexcept* TypeError: pass",
    "try: pass\nexcept* ValueError: pass\nexcept TypeError: pass",
    "foo(x,    y for y in range(3), p)",
    "f(a for a in b, c)",
    "ages = {'Alice'=22, 'Bob'=23}",
    "(0x+1)",
    "x = 0xI",
    "x = 32e-+4",
):
    r = check_err(s)
    print("OFFSET", repr(s), r[0], r[1], r[2], r[3], r[4])

for s in (
    "print(end1 + end2 = ' ')",
    "foo(1=2)",
):
    r = check_err(s)
    print("CALL_ASSIGN", repr(s), r[0], r[1], r[2], r[3])

for s in (
    "for 1 in []: pass",
    "[file for str(file) in []\n]",
):
    r = check_err(s)
    print("FOR_TARGET", repr(s), r[0], r[2], r[3], r[4])

r = check_err("f'{6 0}'")
print("FSTR_COMMA", r[0], r[1], r[2])

# 4. del targets.
for s in ("del None", "del True", "del False", "del ...", "del *x",
          "del (*x)", "del (*x,)", "del (a if True else b)"):
    r = check_err(s)
    print("DEL", s, r[0], r[1])

# 5. Unparenthesized yield in tuple / call rejected.
for s in ("def g(): 1, yield 1", "def g(): f(yield 1)", "def g(): f(yield from ())"):
    r = check_err(s)
    print("YIELD", s, r[0])

# 6. Missed-comma sequence subscript warnings for various literal index types.
for s in ("[[1, 2] [3, 4]]", "[[1, 2] [[3, 4]]]", "[[1, 2] [{3, 4}]]",
          "[[1, 2] [{3: 4}]]", "[[1, 2] ['a']]", "[[1, 2] [1.5]]", "[[1, 2] [None]]"):
    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always", SyntaxWarning)
        compile(s, "<t>", "exec")
    print("WARN_SUB", s, len(w), str(w[0].message) if w else "")

# 7. BOM + non-UTF-8 coding cookie offset (-1).
r = check_err(b"\xef\xbb\xbf#coding: utf8\nprint('hi')\n")
print("BOM_MISMATCH", r[0], r[2], r[3])
