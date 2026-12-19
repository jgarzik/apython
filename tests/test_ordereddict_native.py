# The native collections.OrderedDict: argument checks, views, iterators, and
# how it behaves when dict's own methods are used behind its back.
import copy, gc, pickle, random
from collections import OrderedDict as O
import weakref, sys, re
for f in (lambda: int.__new__(bool), lambda: dict.__new__(O), lambda: tuple.__new__(list), lambda: object.__new__(O),lambda: object.__new__(dict), lambda: dict.__new__(dict), lambda: list.__new__(O), lambda:'__new__' in O.__dict__,
  lambda: O([1]), lambda: O([(1,)]), lambda: O([(1,2,3)]), lambda: O(1), lambda: O(1,2), lambda: O().update(1,2), lambda: O().pop(1), lambda: O().pop(), lambda: O().pop(1,2,3), lambda: O().pop(1,d=3), lambda: O().popitem(), lambda: O().popitem(1,2), lambda: O().popitem(foo=2),
  lambda: O().move_to_end(1), lambda: O().move_to_end(), lambda: O(a=1).pop("a",key=2), lambda: O.fromkeys("abc",value=3), lambda: O.fromkeys(), lambda: O().setdefault(), lambda: O().setdefault([]),lambda: O.fromkeys([[]]),
  lambda: {}|O(a=1), lambda: O(a=1)|3, lambda: type({}|O(a=1)), lambda: O(a=1)<O(), lambda: hash(O()), lambda: O.__doc__, lambda: O.__module__, lambda: sorted(O.__dict__), lambda: O.__mro__, lambda: weakref.ref(O()), lambda: O().__dict__, lambda: O(a=1).keys()&{"a"}, lambda: O(a=1).keys()=={"a"}, lambda:type(iter(O())), lambda: type(O().keys()).__mro__, lambda: type(O().keys()).__module__, lambda: len(O(a=1).items()), lambda: iter(O(a=1,b=2)).__reduce__(), lambda: O.fromkeys.__self__, lambda: O.__init__, lambda: O(a=1).__eq__(3), lambda: O().__class_getitem__, lambda: O[int,str], lambda: O(None),lambda: O((("a",1),["b",2],"cd")), lambda: O(a=1).keys().mapping, lambda: sorted(type(O().keys()).__dict__), lambda: sorted(set(type(iter(O())).__dict__) - {"__getattribute__"})):
    try: r=repr(f())
    except Exception as e: r=type(e).__name__+": "+str(e)
    print(re.sub("0x[0-9a-f]+","X",r))
def g():
    o=O(a=1,b=2)
    for k in o:
        o["c"]=1
def h():
    o=O(a=1,b=2)
    for k in o: o.move_to_end("a")
def i():
    o=O(a=1,b=2); dict.__delitem__(o,"b"); print(len(o)); print(list(o))
def j():
    o=O(a=1,b=2); dict.__setitem__(o,"c",3); print(list(o), len(o)); print(o.items()); print(o); o.move_to_end("c")
def k():
    o=O(); o["me"]=o; print(o); v=O(); v["v"]=v.values(); print(v)
for f in (g,h,i,j,k):
    try: print(f())
    except Exception as e: print(type(e).__name__,e)

# --- __dict__, subclasses, cycles ---
class S(O):
    pass
class Slots(O):
    __slots__ = ("x",)
s = S(a=1, b=2); s.x = 4
print(s, s.__dict__, s.copy(), s.popitem(0), s)
for proto in range(6):
    for o in (O(a=1, b=[2]), s):
        p = pickle.loads(pickle.dumps(o, proto))
        print(p, type(p) is type(o), p.__dict__)
c = copy.deepcopy(s); print(c, c.x)
t = Slots(a=1); t.x = t; t["me"] = t; r = weakref.ref(t); del t; gc.collect(); print(r())
g = O.__dict__["__dict__"]; o = O()
print(g, g.__get__(o)); g.__set__(o, {"z": 2}); print(o.z)
for f in (lambda: g.__set__(o, 3), lambda: g.__delete__(o)):
    try: f()
    except TypeError as e: print(e)
for cls in (O, S):
    o = cls(); o["me"] = o; o.it = iter(o.items()); r = weakref.ref(o)
    del o; gc.collect(); print(r())

# --- against a model ---
def fuzz(cls, seed):
    rnd = random.Random(seed)
    od, model = cls(), []
    keys = [rnd.choice((i, str(i), (i,), i + .5)) for i in range(40)]
    for step in range(3000):
        k = rnd.choice(keys); op = rnd.randrange(11); has = [p for p in model if p[0] == k]
        if op < 4:
            od[k] = step
            if has: has[0][1] = step
            else: model.append([k, step])
        elif op == 4 and has: del od[k]; model.remove(has[0])
        elif op == 5: assert od.pop(k, None) == (has[0][1] if has else None); model = [p for p in model if p[0] != k]
        elif op == 6 and model:
            last = rnd.random() < .5; assert od.popitem(last) == tuple(model.pop(-1 if last else 0))
        elif op == 7 and has:
            last = rnd.random() < .5; od.move_to_end(k, last); model.remove(has[0])
            model.insert(len(model) if last else 0, has[0])
        elif op == 8:
            assert od.setdefault(k, -1) == (has[0][1] if has else -1)
            if not has: model.append([k, -1])
        elif op == 9 and rnd.random() < .02: od.clear(); model = []
        elif op == 10 and rnd.random() < .05: od = od.copy()
        if step % 7 == 0:
            want = [tuple(p) for p in model]
            assert list(od.items()) == want and list(od) == [p[0] for p in want]
            assert list(reversed(od.items())) == want[::-1] and len(od) == len(want)
            assert od == O(want) and list(od.values()) == [p[1] for p in want]
for i in range(6): fuzz((O, S)[i & 1], i)
print("fuzz ok")
