"""Regression tests for compiler, parser, code object, and marshal gaps."""
import ast
import codeop
import marshal
import subprocess
import sys
import warnings

# 1. ast.parse / PyCF_ONLY_AST emits SyntaxWarning (e.g. invalid escape in format spec)
def test_ast_parse_emits_syntax_warning():
    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always")
        tree = ast.parse(r'f"{1:\ }"')
        assert isinstance(tree, ast.Module)
    assert any(issubclass(x.category, SyntaxWarning) for x in w), f"no SyntaxWarning: {w}"

# 2. Empty plain string literal concatenated with f-string does not add Constant('')
def test_fstring_concat_empty_plain_str():
    for src, expected_len in [
        ('f\'"""{1}\'\'\' ', 2),  # Constant('"""'), FormattedValue(1)
        ('"" f"{1}"', 1),
        ('f"{1}" ""', 1),
        ('f"" ""', 0),
    ]:
        node = ast.parse(src).body[0].value
        assert isinstance(node, ast.JoinedStr), src
        assert len(node.values) == expected_len, (src, ast.dump(node))
        for v in node.values:
            assert not (isinstance(v, ast.Constant) and v.value == ""), (src, ast.dump(node))

# 3. *args / **kwargs cannot have default values (PEP 646 / general syntax)
def test_vararg_varkw_defaults_rejected():
    for src in [
        "def f(*args: *b = (1,)): pass",
        "def f(*args = 1): pass",
        "def f(**kw = 1): pass",
        "def f(**kw: int = 1): pass",
        "lambda *args = 1: 0",
        "lambda **kw = 1: 0",
    ]:
        try:
            compile(src, "<test>", "exec")
        except SyntaxError:
            pass
        else:
            raise AssertionError(f"Expected SyntaxError for: {src}")

# 4. Incomplete compound suites (DEDENT before EOF, trailing whitespace, string continuation)
def test_codeop_incomplete_nested_else():
    for src in [
        "if 1:\n pass\n if 1:\n  pass\n else:",
        "def x():\n  pass\n ",
        "def x():\n  pass\n  ",
        "def x():\n  pass\n  # comment",
        "a = 'a\\",
        "a = r'a\\",
    ]:
        res = codeop.compile_command(src)
        assert res is None, f"Expected None (incomplete) for {src!r}, got {res!r}"
    assert codeop.compile_command("def x():\n  pass\n \n") is not None
    try:
        codeop.compile_command("a = 'a")
    except SyntaxError:
        pass
    else:
        raise AssertionError("Expected SyntaxError for unterminated single-quoted string")

# 5. `2 <> 3` without barry_as_FLUFL points SyntaxError at `<` (offset 3)
def test_flufl_diamond_offset():
    try:
        compile("2 <> 3", "<test>", "exec")
    except SyntaxError as exc:
        assert exc.offset == 3, f"Expected offset 3, got {exc.offset}"
    else:
        raise AssertionError("Expected SyntaxError for 2 <> 3")

# 6. Keyword arg followed by generator comprehension suggests == or :=
def test_kwarg_genexp_syntax_hint():
    try:
        compile("dict(a = i for i in range(10))", "<test>", "exec")
    except SyntaxError as exc:
        assert "Maybe you meant '==' or ':=' instead of '='?" in exc.msg, exc.msg
    else:
        raise AssertionError("Expected SyntaxError")

# 7. Bare star before colon in call args reports Invalid star expression
def test_bare_star_before_colon():
    for src in ["f(x, *:)", "f(x = 5, *:)"]:
        try:
            compile(src, "<test>", "exec")
        except SyntaxError as exc:
            assert exc.msg == "Invalid star expression", (src, exc.msg)
        else:
            raise AssertionError(f"Expected SyntaxError for {src}")

# 8. PEP 695 annotation scope error messages for :=, yield, yield from, await
def test_pep695_annotation_scope_errors():
    cases = [
        ("type A[T: (x:=3)] = int", "named expression cannot be used within a TypeVar bound"),
        ("type A[T: (yield 3)] = int", "yield expression cannot be used within a TypeVar bound"),
        ("type A[T: (yield from [])] = int", "yield expression cannot be used within a TypeVar bound"),
        ("type A[T: (await 3)] = int", "await expression cannot be used within a TypeVar bound"),
        ("type A = (x := 3)", "named expression cannot be used within a type alias"),
        ("type A = (yield 3)", "yield expression cannot be used within a type alias"),
        ("type A = (yield from [])", "yield expression cannot be used within a type alias"),
        ("type A = (await 3)", "await expression cannot be used within a type alias"),
        ("class A[T]((x := 3)): ...", "named expression cannot be used within the definition of a generic"),
        ("class A[T]((yield 3)): ...", "yield expression cannot be used within the definition of a generic"),
        ("class A[T]((yield from [])): ...", "yield expression cannot be used within the definition of a generic"),
        ("class A[T]((await 3)): ...", "await expression cannot be used within the definition of a generic"),
        ("async def f():\n    type A = (await 3)", "await expression cannot be used within a type alias"),
    ]
    for src, expected_msg in cases:
        try:
            compile(src, "<test>", "exec")
        except SyntaxError as exc:
            assert exc.msg == expected_msg, (src, exc.msg, expected_msg)
        else:
            raise AssertionError(f"Expected SyntaxError for {src}")

# 9. CO_NESTED flag on nested functions and methods inside functions
def test_co_nested_flag():
    CO_NESTED = 0x10
    ns = {}
    exec(
        "def outer(x):\n"
        "    def inner(y):\n"
        "        return x + y\n"
        "    class C:\n"
        "        def m(self):\n"
        "            return 1\n"
        "    return inner, C\n"
        "class TopC:\n"
        "    def m(self):\n"
        "        return 1\n",
        ns,
    )
    outer, TopC = ns["outer"], ns["TopC"]
    inner, C = outer(4)
    assert not (outer.__code__.co_flags & CO_NESTED)
    assert inner.__code__.co_flags & CO_NESTED
    assert C.m.__code__.co_flags & CO_NESTED
    assert not (TopC.m.__code__.co_flags & CO_NESTED)
    for c in outer.__code__.co_consts:
        if hasattr(c, "co_flags") and c.co_name == "C":
            assert not (c.co_flags & CO_NESTED)

# 10. Dead constant expression statements are omitted from co_consts
def test_optimize_away_dead_const_exprs():
    def optimize_away():
        "doc string"
        "not a docstring"
        53
        0x53
    assert optimize_away.__code__.co_consts == ("doc string", None), optimize_away.__code__.co_consts

# 11. -X no_debug_ranges suppresses column ranges on unmarshaled code objects
def test_marshal_no_debug_ranges():
    def sample(x):
        return x + 1
    data = marshal.dumps(sample.__code__)
    code = (
        "import sys, marshal; "
        "co = marshal.loads(sys.stdin.buffer.read()); "
        "pos = list(co.co_positions()); "
        "assert pos and all(p[2] is None and p[3] is None for p in pos), pos"
    )
    proc = subprocess.run(
        [sys.executable, "-X", "no_debug_ranges", "-c", code],
        input=data,
        capture_output=True,
    )
    assert proc.returncode == 0, proc.stderr.decode(errors="replace")


if __name__ == "__main__":
    failed = []
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
                print(f"PASS {name}")
            except Exception as e:
                print(f"FAIL {name}: {type(e).__name__}: {e}")
                failed.append(name)
    if failed:
        sys.exit(1)
    print("ALL PASSED")
