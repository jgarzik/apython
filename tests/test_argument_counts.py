"""Builtins that used to ignore an argument too many, and a few that checked
their arguments in the wrong order."""
import array
import gc
import marshal
import time

NAN = float("nan")


def t(label, f, *a):
    try:
        r = f(*a)
        print(label, "->", r if not isinstance(r, float) else "a float")
    except Exception as e:
        print(label, type(e).__name__, e)


for name in ("enable", "disable", "isenabled", "get_stats"):
    t(name, getattr(gc, name), 1)
t("isenabled", gc.isenabled)

for name in ("clock_gettime", "clock_gettime_ns", "clock_getres"):
    t(name, getattr(time, name))
    t(name, getattr(time, name), 1, 2)
for name in ("ctime", "gmtime", "localtime"):
    t(name, getattr(time, name), 0, 2)

for c in (list, dict, tuple, set, frozenset, type):
    for a in ((), (int, str)):
        try:
            print(c.__name__, c.__class_getitem__(*a))
        except (TypeError, AttributeError) as e:
            print(c.__name__, type(e).__name__)
print(list.__class_getitem__(int))

x = [9]
t("list.__init__", x.__init__, 1, 2)
print(x)
x.__init__((1, 2))
print(x)
t("marshal.load", marshal.load)
t("marshal.load", marshal.load, 1, 2)

# The three-argument forms check the modulus as they do the exponent.
for recv, meth in ((2, "__pow__"), (2, "__rpow__")):
    for args in ((3, NAN), (3, "x"), (3, None), (3, 5), (1.5, 7), (3, 2.0)):
        t("%s%s" % (meth, args[1:]), getattr(recv, meth), *args)
for meth in ("__pow__", "__rpow__"):
    t("complex " + meth, getattr(1j, meth), 2, 3)
    t("complex " + meth, getattr(1j, meth), 2, None)
    t("complex " + meth, getattr(1j, meth), "x", 3)

a = array.array("d", [1.5, NAN, -NAN])
print(repr(a), a.__repr__(), [a], {"k": a}, "__repr__" in vars(array.array))
t("array.__repr__", a.__repr__, 1)
t("fromunicode", array.array("b").fromunicode, 5)
t("fromunicode", array.array("b").fromunicode, "x")
