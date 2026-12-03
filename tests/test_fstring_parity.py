import ast
import warnings

# 1. Duplicate / mixed grouping in format specifiers
for spec, expected in (
    (",_", "Cannot specify both ',' and '_'."),
    ("_,", "Cannot specify both ',' and '_'."),
    (",,", "Cannot specify ',' with ','."),
    ("__", "Cannot specify '_' with '_'."),
):
    try:
        format(1234, spec)
        assert False, f"expected ValueError for {spec!r}"
    except ValueError as e:
        assert expected in str(e), (spec, str(e))

# 2. Mixing bytes and nonbytes literals wording
for src in ("f'' b''", "b'' f''", "'' b''", "b'' ''"):
    try:
        compile(src, "<test>", "exec")
        assert False
    except SyntaxError as e:
        assert "cannot mix bytes and nonbytes literals" in str(e), (src, str(e))

# 3. Backslash before { / } in f-string literal part + SyntaxWarning once
with warnings.catch_warnings(record=True):
    warnings.simplefilter("always")
    assert eval(r"f'\{6*7}'") == r"\42"
for case, exp in (
    (r"f'\{{\}}'", r"\{\}"),
    (r"f'\{{'", r"\{"),
    (r"f'\{{{1+1}'", r"\{2"),
    (r"f'\}}{1+1}'", r"\}2"),
    (r"f'{1+1}\}}'", r"2\}"),
):
    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always")
        res = eval(case)
        assert res == exp, (case, res, exp)
        assert any(issubclass(x.category, SyntaxWarning) for x in w), (case, w)

with warnings.catch_warnings(record=True) as w:
    warnings.simplefilter("always")
    assert eval(r"f'\{{'") == r"\{"
    assert len(w) == 1 and w[0].category is SyntaxWarning, w

# 4. Multiline f-string AST line numbers
tree = ast.parse("a = 1\n\nb = f'''\n  {a * \n\n       len('x')}'''\n")
binop = tree.body[1].value.values[1].value
assert binop.lineno == 4, binop.lineno
assert binop.left.lineno == 4, binop.left.lineno
assert binop.right.lineno == 6, binop.right.lineno

# 5. Escape sequences in format specifiers
class CustomFormat:
    def __format__(self, spec):
        return spec

assert f"{CustomFormat():\n}" == "\n"
assert rf"{CustomFormat():\n}" == "\n"

# 6. Debug conversion with comment + newline + spaces
assert (
    f"{1+2 = # my comment
  }"
    == "1+2 = \n  3"
)

# 7. Unparenthesized tuple in f-string field + trailing junk
assert f"{3,}" == "(3,)"
assert f"{1, 2}" == "(1, 2)"

# 8. Malformed \N character escape in f-string
for bad in (r"f'\N'", r"f'\N{abc'", r"f'\N123'"):
    try:
        compile(bad, "<test>", "exec")
        assert False
    except SyntaxError as e:
        assert "malformed \\N character escape" in str(e), (bad, str(e))

# 9. Unterminated f-string literal wording
for src, msg in (
    ("f'", "unterminated f-string literal"),
    ('f"', "unterminated f-string literal"),
    ("f'''", "unterminated triple-quoted f-string literal"),
    ('f"""', "unterminated triple-quoted f-string literal"),
):
    try:
        compile(src, "<test>", "exec")
        assert False
    except SyntaxError as e:
        assert msg in str(e), (src, str(e))

# 10. Nested too deeply (format spec > 2, nested f-strings > 150)
try:
    compile('f"{1+2:{1+2:{1+1:{1}}}}"', "<test>", "exec")
    assert False
except SyntaxError as e:
    assert "f-string: expressions nested too deeply" in str(e), str(e)

nested = "1+1"
for _ in range(160):
    nested = f'f"{{{nested}}}"'
try:
    compile(nested, "<test>", "exec")
    assert False
except SyntaxError as e:
    assert "too many nested f-strings" in str(e), str(e)

# 11. Empty expression, invalid expression, and conversion error diagnostics
for src, msg in (
    ("f'{}'", "f-string: valid expression required before '}'"),
    ("f'{ }'", "f-string: valid expression required before '}'"),
    ("f'{\n}'", "f-string: valid expression required before '}'"),
    ("f'{!s}'", "f-string: valid expression required before '!'"),
    ("f'{:10}'", "f-string: valid expression required before ':'"),
    ("f'{=}'", "f-string: valid expression required before '='"),
    ("f'{.}'", "f-string: expecting a valid expression after '{'"),
    ("f'{,}'", "f-string: expecting a valid expression after '{'"),
    ("f'{**a}'", "f-string: expecting a valid expression after '{'"),
    ("f'{4:{/5}}'", "f-string: expecting a valid expression after '{'"),
    ("f'{3!}'", "f-string: missing conversion character"),
    ("f'{3!:}'", "f-string: missing conversion character"),
    ("f'{3!g}'", "f-string: invalid conversion character 'g': expected 's', 'r', or 'a'"),
    ("f'{3!ss}'", "f-string: invalid conversion character 'ss': expected 's', 'r', or 'a'"),
    ("f'{3!3}'", "f-string: invalid conversion character"),
    ("f'{3! s}'", "f-string: conversion type must come right after the exclamanation mark"),
    ("f'{3!g'", "f-string: expecting '}'"),
    ("f'{3!s x}'", "f-string: expecting ':' or '}'"),
):
    try:
        compile(src, "<test>", "exec")
        assert False, f"expected SyntaxError for {src!r}"
    except SyntaxError as e:
        assert msg in str(e), (src, msg, str(e))

print("PASS")
