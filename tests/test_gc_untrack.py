"""Which containers the collector follows, and when it stops."""
import gc


class Plain:
    pass


def show(label, x):
    before = gc.is_tracked(x)
    gc.collect()
    gc.collect()
    print(label, before, gc.is_tracked(x))


obj = object()
for label, d in [
        ("empty", {}), ("atoms", {1: "a", "b": 2.5}), ("object", {1: obj}),
        ("type", {1: int, (None, True, ()): dict}), ("nested", {(1, obj): 3}),
        ("list", {1: []}), ("dict", {1: {}}), ("tuple of list", {1: ([],)}),
        ("instance", {1: Plain()}), ("class", {1: Plain}),
        ("key", {Plain(): 1}), ("dict()", dict(x=1, y=obj)),
        ("comprehension", {i: str(i) for i in range(50)}),
        ("fromkeys", dict.fromkeys([1, (2, obj)]))]:
    show(label, d)
    show(label + " copy", d.copy())

d = {1: [], 2: "x"}
show("with a list", d)
d[1] = None
show("list replaced", d)
d[1] = []
show("list put back", d)
del d[1]
show("list deleted", d)
d.setdefault(3, []).append(d)
show("cycle", d)
d.clear()
show("cleared", d)
d.update({4: [d]})
show("updated", d)
d.pop(4)
gc.collect()
d |= {5: [d]}
show("merged", d)
del d

# An untracked dict that gets a cycle later is still collected.
import weakref
for store in ("item", "update", "setdefault", "ior"):
    d = {"k": 1, 2: 3}
    d["k"] = []
    d["k"] = 1
    gc.collect()
    p = Plain()
    p.d = d
    ref = weakref.ref(p)
    if store == "item":
        d["k"] = p
    elif store == "update":
        d.update(k=p)
    elif store == "setdefault":
        d.setdefault("z", p)
    else:
        d |= {"k": p}
    del p, d
    gc.collect()
    print(store, ref() is None)

for label, t in [
        ("atoms", tuple([1, 2.5, "a"])), ("object", tuple([obj])),
        ("type", tuple([1, (None, ()), int])), ("list", tuple([[]])),
        ("nested", tuple([tuple([1, obj]), "y", tuple([2, 3])])),
        ("class", tuple([Plain]))]:
    show("tuple " + label, t)


class D(dict):
    pass


class T(tuple):
    pass


show("dict subclass", D())
show("tuple subclass", T())
ns = {}
exec("x = 1\ndef f():\n global x\n x = x + 1\n return x\n", ns)
for _ in range(50):
    ns["f"]()
del ns["f"], ns["__builtins__"]
show("namespace", {k: ns[k] for k in ns})
