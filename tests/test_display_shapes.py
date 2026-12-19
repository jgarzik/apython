"""Lists, sets, tuples and starred calls of every size and mixture."""


def f(*args, **kwargs):
    return args, kwargs


log = []


def t(x):
    log.append(x)
    return x


def check(src, names=None):
    log.clear()
    env = {"f": f, "t": t, "a": [7, 8], "b": (9,), "s": "xy", "e": [], "k": {"p": 1}}
    try:
        r = eval(src, env)
    except Exception as ex:
        r = type(ex).__name__, str(ex)
    if isinstance(r, set):
        r = sorted(r, key=repr)
    print(src[:40], len(src), r, log)


for n in (0, 1, 2, 3, 4, 29, 30, 31, 32, 100):
    consts = ", ".join(map(str, range(n)))
    calls = ", ".join(f"t({i})" for i in range(n))
    for items in (consts, calls):
        tail = "," if n == 1 else ""
        check(f"[{items}]")
        check(f"({items}{tail})")
        if n:
            check(f"{{{items}}}")
            check(f"[*a, {items}]")
            check(f"[{items}, *a]")
            check(f"({items}, *a, *b)")
            check(f"{{{items}, *a}}")
            check(f"f({items}, *a)")
            check(f"f({items}, **k)")
            check(f"f(*s, {items}, *e, q=t('q'))")

for src in ("[*e]", "(*e,)", "{*e}", "f(*e)", "f(*e, *e)", "f(**k)", "f(x=1, *a)",
            "f(1, 2, 3, x=1, *a, y=2, **k)", "[1, 2, 3, *5]", "f(1, *5, 2)", "f(*5)",
            "{1, 2, *5}", "{[], 1, 2}", "{1, 2, *[[]]}", "[[1, 2, 3], [4, 5, 6]]",
            "[(1, 2), 3, {4: 5}]", "['a b', b'c d', 1.5j, None, True, ...]",
            "{1, 1.0, True, 0, False}", "[-1, +2, ~3]", "{'x', 'y', 'z'} == set('xyz')"):
    check(src)


# A folded constant is copied, never shared.
def fresh():
    return [1, 2, 3], {1, 2, 3}


p, q = fresh()
p.append(4)
q.add(4)
print(fresh())

print(compile("[" + "a, " * 1000 + "]", "x", "eval").co_stacksize,
      compile("[" + "1, " * 1000 + "]", "x", "eval").co_stacksize)
