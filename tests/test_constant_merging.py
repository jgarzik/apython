"""Equal constants are one object throughout a compile."""
import ast


def a():
    return ("not a name", 1000000000000000000000, b"by tes", (1, "x y"), 1.5j,
            "x y", {}, (2, (b"q r", 1.5j)))


def b():
    return ("not a name", 1000000000000000000000, b"by tes", (1, "x y"), 1.5j,
            "x y", {}, (2, (b"q r", 1.5j)))


print([p is q for p, q in zip(a(), b())])
print(a()[5] is a()[3][1], a()[7][1][1] is a()[4])
print(a.__code__.co_consts is b.__code__.co_consts)

in_a = lambda x: x in {"p q", (1, "x y")}
in_b = lambda x: x in {"p q", (1, "x y")}
print(in_a.__code__.co_consts is in_b.__code__.co_consts,
      (1, "x y") in in_a.__code__.co_consts[1],
      any(v is a()[3] for v in in_a.__code__.co_consts[1]))

f1 = lambda x: x.y.z
f2 = lambda a: a.y.z
print(f1.__code__.co_names is f2.__code__.co_names,
      f1.__code__.co_linetable is f2.__code__.co_linetable,
      f1.__code__.co_varnames == f2.__code__.co_varnames)


# What == calls equal and a constant must not.
def kinds():
    return (0.0, -0.0, 0, False, 1, True, 1.0, 0j, -0.0j, -0j, 1 + 0j,
            (0.0,), (-0.0,), (0,), (False,), (0j,), (-0.0j,),
            b"a", "a", (b"a",), ("a",), ((1,),), ((True,),), ((1.0,),))


for fold in (kinds, eval("lambda: [1, 1.0, True, (1, 2), (1.0, 2), (True, 2)]")):
    print(fold())
    print(fold.__code__.co_consts)


def sets(x):
    return (x in {1, 2}, x in {1.0, 2}, x in {True, 2}, x in {0.0}, x in {-0.0},
            x in {(1,), 3}, x in {(True,), 3})


print([sorted(map(repr, c)) for c in sets.__code__.co_consts[1:]])


# Repeats within one function share a slot.
def repeats():
    return [1.5j, 1.5j, 10 ** 25, 10 ** 25, b"x y", b"x y", "q r", "q r",
            (1.5, b"z z"), (1.5, b"z z")][0]


print(repeats.__code__.co_consts)

# Nested deeper than is worth merging, and a tree's own objects.
src = "x = " + "(" * 150 + "1.5" + ",)" * 150
ns = {}
exec(compile(src, "<deep>", "exec"), ns)
depth, v = 0, ns["x"]
while isinstance(v, tuple):
    depth, v = depth + 1, v[0]
print(depth, v)

big = 10 ** 30
tree = ast.Expression(ast.Tuple([ast.Constant(big), ast.Constant(10 ** 30),
                                 ast.Constant((10 ** 30, "s s")),
                                 ast.Constant(frozenset({10 ** 30}))], ast.Load()))
code = compile(ast.fix_missing_locations(tree), "<tree>", "eval")
r = eval(code)
print(r[0] is r[1], r[0] is r[2][0], r)
