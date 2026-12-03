# exec()'s one keyword, closure=, and the keywords exec and eval refuse.
#
# exec(source, globals=None, locals=None, /, *, closure=None): globals and
# locals are positional-only, closure is keyword-only and supplies the cells
# a code object's free variables read.  A builtin receives its keyword
# values after its positionals, named by a pending tuple it has to consume;
# exec and eval never looked, so `closure=f.__closure__` arrived as the
# LOCALS mapping -- the frame's f_locals was the tuple of cells, and
# traceback.py's NameError suggestion code died on len() of a cell inside
# unittest's own error reporting, taking all of test_builtin down with it.
import sys
from types import CellType


def show(label, thunk):
    try:
        r = thunk()
        print(label, "->", r)
    except TypeError as e:
        print(label, "-> TypeError:", e)


def make():
    a = 2
    b = 3
    result = 0

    def three():
        nonlocal result, a, b
        result = a * b

    def get():
        return result

    return three, get


three, get = make()
G = dict(three.__globals__)

print("--- closure= supplies the cells ---")
exec(three.__code__, G, closure=three.__closure__)
print("result", get())

cells = list(three.__closure__)
names = three.__code__.co_freevars
idx = {n: i for i, n in enumerate(names)}
manual = [None] * len(names)
manual[idx["a"]] = CellType(35)
manual[idx["b"]] = CellType(72)
manual[idx["result"]] = cells[idx["result"]]
exec(three.__code__, G, closure=tuple(manual))
print("manual result", get())

# closure=None is the same as no closure at all
exec("x = 5", G, closure=None)
print("closure=None", G["x"])

# locals still work alongside closure
L = {}
exec(three.__code__, G, L, closure=three.__closure__)
print("with locals", get(), L)

print("--- the closure is checked ---")
def plain():
    return 15


show("no free vars", lambda: exec(plain.__code__, G, closure=three.__closure__))
show("missing", lambda: exec(three.__code__, G))
show("too short", lambda: exec(three.__code__, G, closure=three.__closure__[:1]))
show("not a tuple", lambda: exec(three.__code__, G, closure=list(three.__closure__)))
show("not cells", lambda: exec(three.__code__, G, closure=(1, 2, 3)))
show("source not code", lambda: exec("x = 1", G, closure=three.__closure__))

print("--- keywords exec and eval refuse ---")
show("exec foo=", lambda: exec("x = 1", {}, foo={}))
show("exec globals=", lambda: exec("x = 1", globals={}))
show("exec locals=", lambda: exec("x = 1", {}, locals={}))
show("eval foo=", lambda: eval("1", {}, foo={}))
show("eval globals=", lambda: eval("1", globals={}))
show("eval plain", lambda: eval("1 + 1"))

print("--- a NameError in exec'd code renders through traceback.py ---")
import traceback


def unbound():
    def inner():
        return zz
    zz = 1
    del zz
    return inner


u = unbound()
try:
    exec(u.__code__, G, closure=u.__closure__)
except NameError as e:
    lines = traceback.format_exception(e)
    print(lines[-1].strip())
