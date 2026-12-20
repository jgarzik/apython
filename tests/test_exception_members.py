# The named attributes of built-in exceptions are members: they are not in the
# instance's __dict__, and what a subclass says about a name comes first.
import copy
import pickle


def t(name, f):
    try:
        print(name, f())
    except Exception as e:
        print(name, type(e).__name__, e)


def attr(E, *a, **k):
    return E(*a, **k)


cases = [
    (ImportError("a", name="n", path="p"), ("msg", "name", "path", "name_from")),
    (ImportError("a"), ("msg", "name", "path", "name_from")),
    (ModuleNotFoundError("a", "b", name="n"), ("msg", "name", "path")),
    (AttributeError("a", name="x", obj=5), ("name", "obj")),
    (AttributeError("a"), ("name", "obj")),
    (NameError("a", name="x"), ("name",)),
    (UnboundLocalError("a"), ("name",)),
    (StopIteration(3), ("value",)),
    (StopAsyncIteration(3), ("value",)),
    (SystemExit(4), ("code",)),
    (SystemExit(4, 5), ("code",)),
    (SyntaxError("m", ("f", 1, 2, "t")), ("msg", "filename", "lineno", "offset", "text", "end_lineno", "end_offset", "print_file_and_line")),
    (SyntaxError("m"), ("msg", "filename", "lineno")),
    (UnicodeEncodeError("a", "b", 0, 1, "r"), ("encoding", "object", "start", "end", "reason")),
    (UnicodeTranslateError("b", 0, 1, "r"), ("object", "start", "end", "reason")),
    (UnicodeError("a"), ("start", "reason", "encoding")),
    (OSError(2, "a", "f"), ("errno", "strerror", "filename")),
    (ValueError("a"), ("name", "value", "code", "msg", "path", "obj")),
]
for e, names in cases:
    kind = type(e).__name__
    print(kind, e.__dict__, e.__getstate__())
    for n in names:
        t(kind + "." + n, lambda: getattr(e, n))
    t(kind + " reduce", lambda: e.__reduce__())
    for n in names:
        if n in ("start", "end", "object", "encoding", "reason") and kind != "UnicodeError":
            continue
        t(kind + " set " + n, lambda: setattr(e, n, 7))
        t(kind + "." + n, lambda: getattr(e, n))
    e.extra = 1
    print(kind, e.__dict__, e.__getstate__())
    t(kind + " reduce", lambda: e.__reduce__())
    for how in (copy.copy, lambda e: pickle.loads(pickle.dumps(e))):
        t(kind + " copied", lambda: [getattr(how(e), n, "none") for n in names + ("extra",)])
    for n in names:
        if kind.startswith("Unicode") and kind != "UnicodeError" or kind == "FileNotFoundError":
            continue
        t(kind + " del " + n, lambda: delattr(e, n))
        t(kind + "." + n, lambda: getattr(e, n))
    e.__dict__ = {"name": "from the dict", "value": "from the dict", "other": 1}
    t(kind + " replaced", lambda: (getattr(e, "name", "none"), getattr(e, "value", "none"), e.other))


# What fills them in by itself.
for src in ("import no.such", "None.zip", "nosuch", "from os import nosuch", "1 +", "def f():\n  x\n y"):
    try:
        exec(compile(src, "f", "exec"), {})
    except Exception as e:
        print(type(e).__name__, e.__dict__, getattr(e, "name", "-"), getattr(e, "lineno", "-"))


class Named(ImportError):
    name = "the class's"


class Prop(AttributeError):
    @property
    def name(self):
        return "computed"

    @name.setter
    def name(self, v):
        print("setter", v)


class Slots(ValueError):
    __slots__ = ("a", "b")


n = Named("x", name="given")
print(n.name, n.__dict__)
n.name = "mine"
print(n.name, n.__dict__)
p = Prop("x", name="given", obj=3)
print(p.name, p.obj, p.__dict__)
p.name = 5
print(p.name, p.__dict__)
s = Slots("x")
t("unset", lambda: s.a)
s.a = 1
s.c = 2
print(s.a, s.c, s.__dict__)
t("del", lambda: delattr(s, "a"))
t("gone", lambda: s.a)
t("again", lambda: delattr(s, "a"))


class Hook:
    def __getattr__(self, n):
        raise AttributeError("no " + n)


try:
    Hook().spam
except AttributeError as e:
    print(e.name, type(e.obj).__name__, e.__dict__)


# What a slot or a group holds is released, by hand and by the collector.
import gc
import weakref


class Thing:
    pass


class SlotGroup(ExceptionGroup):
    __slots__ = ("held", "other")


class SlotOS(OSError):
    __slots__ = ("held", "other")


for make in (lambda: Slots("x"), lambda: SlotGroup("m", [ValueError(1)]), lambda: SlotOS(2, "x")):
    name = "a" if type(make()) is Slots else "held"
    for cyclic in (False, True):
        e = make()
        t("unset", lambda: getattr(e, name))
        thing = Thing()
        w = weakref.ref(thing)
        setattr(e, name, thing)
        if cyclic:
            thing.back = e
        del thing
        e = None
        if cyclic:
            gc.collect()
        print(type(make()).__name__, cyclic, w())
g = SlotGroup("m", [ValueError(1), TypeError(2)])
g.held = 1
part, rest = g.split(ValueError)
print(type(part).__name__, part.exceptions, rest.exceptions)
