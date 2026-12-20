"""How deep a source may nest, and the exception past that."""
import ast


def attempt(label, f, *args):
    try:
        f(*args)
    except BaseException as e:
        print(label, type(e).__name__, e)
    else:
        print(label, "ok")


def unary(n):
    return "-" * n + "a"


def chain(piece):
    return lambda n: "a" + piece * n


def elifs(n):
    return "if a: pass\n" + "elif a: pass\n" * n


def ternary(n):
    return "a if b else " * n + "c"


def dotted_pattern(n):
    return "match a:\n case a" + ".b" * n + ": pass"


def parse(src):
    return ast.parse(src)


def build(src):
    return compile(src, "<deep>", "exec")


def reload(src):
    return compile(ast.parse(src), "<deep>", "exec")


for name, make, good in [
        ("unary", unary, 5000),
        ("call", chain("()"), 9000),
        ("attribute", chain(".b"), 9000),
        ("subscript", chain("[0]"), 9000),
        ("sum", chain("+1"), 9000),
        ("boolean", chain(" and b or c"), 3000),
        ("elif", elifs, 4000),
        ("ternary", ternary, 5000),
        ("pattern", dotted_pattern, 9000)]:
    for n in (90, 250, good, 100000):
        src = make(n)
        attempt(f"{name} {n} parse:", parse, src)
        attempt(f"{name} {n} compile:", build, src)
        if n == good:
            attempt(f"{name} {n} from a tree:", reload, src)


# A tree made by hand has no parser to refuse it.
def tall(n):
    node = ast.Name("a", ast.Load())
    for _ in range(n):
        node = ast.UnaryOp(ast.Not(), node)
    return ast.fix_missing_locations(ast.Expression(node))


code = compile(tall(300), "<tall>", "eval")
print(eval(code, {"a": 1}))

# The depth is a property of one compile, not of the ones before it.
for _ in range(3):
    attempt("short:", build, "a = (1 + 2) * 3")


# What a pattern that takes everything is called.
for src in ("case _: pass\n case 1: pass",
            "case x: pass\n case 1: pass",
            "case _ | 1: pass",
            "case xy | 1: pass",
            "case (_ as z) | 1: pass",
            "case 1 | _: pass\n case 2: pass",
            "case [x | 1]: pass",
            "case (1 | (2 | nm)): pass\n case 3: pass"):
    try:
        compile("match a:\n " + src, "<pattern>", "exec")
        print("ok")
    except SyntaxError as e:
        print(e.msg, e.lineno, e.offset, e.end_lineno, e.end_offset)
