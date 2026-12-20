"""Cycles through what a subclass adds to a static type, and through type aliases."""
import _queue
import _struct
import collections
import functools
import gc
import types
import weakref


def identity(*args):
    return args


BASES = [
    ("partial", functools.partial, (identity, 1), lambda o: o.args),
    ("deque", collections.deque, ([1, 2],), list),
    ("OrderedDict", collections.OrderedDict, ([(1, 2)],), lambda o: list(o.items())),
    ("dict", dict, ([(1, 2)],), lambda o: list(o.items())),
    ("list", list, ([1],), list),
    ("set", set, ([1],), list),
    ("property", property, (identity,), lambda o: o.fget is identity),
    ("staticmethod", staticmethod, (identity,), lambda o: o.__func__ is identity),
    ("classmethod", classmethod, (identity,), lambda o: o.__func__ is identity),
    ("SimpleNamespace", types.SimpleNamespace, (), lambda o: sorted(o.__dict__)),
    ("ModuleType", types.ModuleType, ("m",), lambda o: o.__name__),
    ("map", map, (identity, [1]), list),
    ("filter", filter, (None, [1]), list),
    ("zip", zip, ([1],), list),
    ("enumerate", enumerate, ([1],), list),
    ("reversed", reversed, ((1,),), list),
    ("SimpleQueue", _queue.SimpleQueue, (), lambda o: o.qsize()),
    # Cleared before any finalizer runs, though what it refers to is alive.
    ("ref", weakref.ref, (identity,), lambda o: o()),
    ("Struct", _struct.Struct, ("i",), lambda o: o.format),
]


class Marker:
    pass


def check(name, base, args, look):
    seen = []

    class WithDict(base):
        def __del__(self):
            seen.append((look(self), self.tag))

    class WithSlots(base):
        __slots__ = ("me", "mark")

    obj = WithDict(*args)
    obj.tag = "tag"
    obj.me = obj
    del obj
    gc.collect()
    obj = WithSlots(*args)
    obj.me = obj
    obj.mark = Marker()
    ref = weakref.ref(obj.mark)
    del obj
    gc.collect()
    print(name, seen, ref() is None)
    classes = [weakref.ref(WithDict), weakref.ref(WithSlots)]
    del WithDict, WithSlots
    gc.collect()
    print("   classes freed", [c() is None for c in classes])


for row in BASES:
    check(*row)


def annotated(label, make):
    class C:
        pass

    C.x = make(C)
    ref = weakref.ref(C)
    del C
    gc.collect()
    print(label, ref() is None)


annotated("list[C]", lambda C: list[C])
annotated("tuple[C, ...]", lambda C: tuple[C, ...])
annotated("C | int", lambda C: C | int)
annotated("list[C] | None", lambda C: list[C] | None)
annotated("iter(list[C])", lambda C: iter(list[C]))
annotated("*list[C]", lambda C: next(iter(list[C])))
print(gc.is_tracked(list[int]), gc.is_tracked(int | str))


class Alias(types.GenericAlias):
    pass


alias = Alias(list, int)
alias_class = weakref.ref(Alias)
del alias, Alias
gc.collect()
print("alias subclass freed", alias_class() is None)
