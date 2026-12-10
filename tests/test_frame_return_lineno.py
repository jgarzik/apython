# A frame object outliving its frame reports the line the frame LEFT from.
#
# The return opcode that returns a cached top of stack published no position,
# so the frame was detached with the position of its last call -- the
# sys._getframe() itself -- and f_lineno named that line instead of the
# `return`.
import sys


def returns_local():
    fr = sys._getframe()
    x = 1
    return fr


def returns_expr():
    fr = sys._getframe()
    holder.append(fr)
    return len(holder) + 1


def returns_const():
    holder.append(sys._getframe())
    y = 2
    return None


def returns_implicit():
    holder.append(sys._getframe())
    z = 3


def raises():
    holder.append(sys._getframe())
    w = 4
    raise ValueError(w)


holder = []
fr = returns_local()
print("local", fr.f_lineno, fr.f_lasti > 0)
returns_expr()
print("expr", holder[-1].f_lineno)
returns_const()
print("const", holder[-1].f_lineno)
returns_implicit()
print("implicit", holder[-1].f_lineno)
try:
    raises()
except ValueError:
    pass
print("raise", holder[-1].f_lineno)
print("repr", repr(fr).split(" line ")[1])
# Asked twice: the first answer is kept.
print("again", fr.f_lineno, fr.f_lineno)
