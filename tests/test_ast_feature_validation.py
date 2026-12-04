# Differential test for _feature_version gating, type_comments/func_type edge
# cases, _ast metadata/init semantics, and _ast_load validation.

import ast


def try_parse(src, **kw):
    try:
        t = ast.parse(src, **kw)
        return "OK:" + ast.dump(t)
    except Exception as e:
        return "%s:%s" % (type(e).__name__, e.msg if isinstance(e, SyntaxError) else e)


# 1. _feature_version gating across Python 3.4..3.12.
cases = [
    ("a @ b", (3, 4), (3, 5)),
    ("1_000", (3, 5), (3, 6)),
    ("async def f(): [x async for x in y]", (3, 5), (3, 6)),
    ("async = 1\nawait = 2", (3, 4), (3, 7)),
    ("async def f(): await x", (3, 5), (3, 6)),
    ("(x := 1)", (3, 7), (3, 8)),
    ("def f(a, /): pass", (3, 7), (3, 8)),
    ("try:\n pass\nexcept* ValueError:\n pass", (3, 10), (3, 11)),
    ("type X = int", (3, 11), (3, 12)),
    ("def f[T](x: T) -> T: return x", (3, 11), (3, 12)),
]
for src, v_lo, v_hi in cases:
    r_lo = try_parse(src, feature_version=v_lo).split(":")[0]
    r_hi = try_parse(src, feature_version=v_hi).split(":")[0]
    print("FVER", repr(src[:18]), v_lo, r_lo, v_hi, r_hi)

# 2. type_comments and func_type edge cases.
print("FT_STAR", try_parse("(*int, **str) -> bool", mode="func_type"))
print("FT_BAD_ORDER", try_parse("(**str, int) -> bool", mode="func_type").split(":")[0])
try:
    compile("() -> None", "<t>", "func_type")
    print("FT_NOFLAG_UNEXPECTED")
except ValueError as e:
    print("FT_NOFLAG", "PyCF_ONLY_AST" in str(e))

t_tc = ast.parse(
    "def f(\n"
    "    a,  # type: int\n"
    "    b  # type: str\n"
    "):\n"
    "    x = f(  # type: ignore[arg-type]\n"
    "        1\n"
    "    )\n",
    type_comments=True,
)
print("TC_ARGS", [a.type_comment for a in t_tc.body[0].args.args])
print("TC_IGNORES", [(i.lineno, i.tag) for i in t_tc.type_ignores])
print("TC_DUP_DEF", try_parse("def f():  # type: () -> None\n    # type: () -> None\n    pass\n", type_comments=True).split(":")[0])
print("TC_IF_SUITE", try_parse("if x:\n    # type: int\n    pass\n", type_comments=True).split(":")[0])

# 3. _ast metadata, init, u-prefix kind, eval indent, and parse-in-error context.
print("DOC_NAME", ast.Name.__doc__)
print("DOC_GTE", ast.GtE.__doc__)
print("DOC_AST", ast.AST.__doc__)
print("UKIND", ast.parse('u"abc"', mode="eval").body.kind, ast.parse('"abc"', mode="eval").body.kind)
print("END_DEFAULTS", ast.Call(func=ast.Name("f", ast.Load()), args=[], keywords=[]).end_lineno)

try:
    ast.Constant(1, value=2)
except TypeError as e:
    print("DUP_KW", "multiple values" in str(e))

try:
    ast.literal_eval("\n -1")
except IndentationError as e:
    print("EVAL_INDENT", e.msg)

try:
    1 / 0
except ZeroDivisionError:
    try:
        ast.literal_eval(r"'\U'")
    except SyntaxError as e:
        print("PARSE_CTX", type(e.__context__).__name__)

# 4. _ast_load validation edge cases.
def check_compile(mod):
    try:
        compile(mod, "<t>", "exec")
        return "OK"
    except Exception as e:
        return "%s:%s" % (type(e).__name__, e)

m_none_stmt = ast.Module([None], [])
print("VAL_NONE_STMT", check_compile(m_none_stmt).split(":")[0])

m_none_expr = ast.Module([ast.Expr(ast.List([None], ast.Load()))], [])
ast.fix_missing_locations(m_none_expr)
print("VAL_NONE_EXPR", check_compile(m_none_expr).split(":")[0])

m_yf = ast.parse("def f():\n yield from g()")
m_yf.body[0].body[0].value.value = None
print("VAL_YF", check_compile(m_yf).split(":")[0])

m_pos = ast.parse("a = 1")
m_pos.body[0].lineno = 10
m_pos.body[0].end_lineno = 1
print("VAL_POS", check_compile(m_pos).split(":")[0])

e_const = ast.Expression(ast.Constant((1, int)))
ast.fix_missing_locations(e_const)
try:
    compile(e_const, "<t>", "eval")
except TypeError as e:
    print("VAL_CONST", "invalid type in Constant: type" in str(e))

m_match = ast.Module([
    ast.Match(
        subject=ast.Name("x", ast.Load()),
        cases=[ast.match_case(pattern=ast.MatchValue(ast.Constant(...)), body=[ast.Pass()])],
    )
], [])
ast.fix_missing_locations(m_match)
print("VAL_MATCH", check_compile(m_match).split(":")[0])
