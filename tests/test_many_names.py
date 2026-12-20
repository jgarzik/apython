# Units with more names, constants and locals than are searched one by one, and
# the positions of an f-string's pieces taken out of order.
import ast

N = 300


def run(src):
    ns = {}
    exec(compile(src, "many", "exec"), ns)
    return ns


# Constants that are equal but not the same keep their own slots.
src = "v = [" + ", ".join(f"f({i}), f({i}.0), f('{i}')" for i in range(N))
src += ", f(True), f(False), f(-0.0), f(0.0), f(0j), f(1), f(1.0), f('1'), f(b'1')]"
ns = {"f": repr}
code = compile(src, "consts", "exec")
exec(code, ns)
print(ns["v"][:6], ns["v"][-9:], len(ns["v"]))
print(len(code.co_consts) == len({(type(c), repr(c)) for c in code.co_consts}))

# Names at module level, read in another order than they were bound.
src = "".join(f"n{i} = {i}\n" for i in range(N))
src += "t = [" + ", ".join(f"n{(i * 7) % N}" for i in range(N)) + "]\n"
code = compile(src, "names", "exec")
print(run(src)["t"] == [(i * 7) % N for i in range(N)])
print(code.co_names == tuple(f"n{i}" for i in range(N)) + ("t",))

# Parameters, locals, cells and free variables.
src = "def f(" + ", ".join(f"p{i}" for i in range(N)) + ", *a, k, **kw):\n"
src += "".join(f"    x{i} = p{i}\n" for i in reversed(range(N)))
src += "".join(f"    c{i} = {i}\n" for i in range(N))
src += "    def g():\n        return ["
src += ", ".join(f"c{(i * 11) % N}" for i in range(N)) + ", p3, p299]\n"
src += "    return g, sum([" + ", ".join(f"x{i}" for i in range(N)) + "])\n"
f = run(src)["f"]
g, total = f(*range(N), k=0)
print(total == sum(range(N)), g()[:5], g()[-3:])
print(f.__code__.co_varnames[:3], f.__code__.co_varnames[N:N + 5])
print(f.__code__.co_cellvars[:4] + f.__code__.co_cellvars[-3:])
print(g.__code__.co_freevars == tuple(sorted(g.__code__.co_freevars)))

# Comprehension variables with slots in a function that has many already.
src = "def f(y):\n" + "".join(f"    x{i} = {i}\n" for i in range(N))
src += "".join(f"    x{i} += sum([z{i} * x{i} for z{i} in y])\n" for i in range(N))
src += "    return [" + ", ".join(f"x{i}" for i in range(N)) + "]\n"
print(run(src)["f"]([1, 2]) == [i * 4 for i in range(N)])

# Every piece of an f-string is where the source has it.
src = '''x = f"""é{a}
{b!r:>{w}} 中 {
  c
  + d:{
w}.{p}} {{ }} {e = } {
 f"{g} {
   h}" }
 {i:%H
}{j}"""; y = f"{k}" f"é{l:{m}}" f\'\'\'{n}
{o}\'\'\'
'''
for node in ast.walk(ast.parse(src)):
    if getattr(node, "value", None) == "":
        continue                        # 3.12.3 has one after a nested field
    if hasattr(node, "lineno"):
        name = getattr(node, "id", getattr(node, "value", ""))
        print(type(node).__name__, name if isinstance(name, str) else "",
              node.lineno, node.col_offset, node.end_lineno, node.end_col_offset)

src = "f'''" + "".join("{a}é\n" + "{b:{c}}" for i in range(N)) + "'''"
tree = ast.parse(src)
names = [(n.lineno, n.col_offset, n.id) for n in ast.walk(tree) if isinstance(n, ast.Name)]
print(len(names), sorted(names)[:4], sorted(names)[-3:])
