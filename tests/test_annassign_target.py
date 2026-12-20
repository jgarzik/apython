# An annotated target with no value still evaluates the parts of the target.
log = []


def f(x):
    log.append(x)
    return x


class O:
    pass


o = O()
f(o).attr: f("ann")
f([1])[f(0)]: f("ann2")
f([1])[f(1):f(2)]: int
f([1])[f(3):f(4):f(5), f(6)]: int
(f(o).a).b if 0 else 1
print([x if not isinstance(x, O) else "o" for x in log])


def g():
    log.clear()
    f(o).attr: f("ann")
    f([1])[f(0)]: f("ann2")
    f([1])[f(1):, f(2)]: int
    print([x if not isinstance(x, O) else "o" for x in log])


g()


def bad():
    undefined_name.x: int


try:
    bad()
except NameError as e:
    print(e)
print(__annotations__)
for s in ("a[*b]: int", "a[*b, 1:2]: int", "(a.b): int", "(a): int = 1", "a.b.c: int = 2"):
    try:
        compile(s, "f", "exec")
        print("ok", s)
    except SyntaxError as e:
        print(e.msg, e.offset, s)
