"""What sys.setprofile's c_call, c_return and c_exception events name."""
import sys, re, types
seen=[]
def hook(f,e,a):
    if e.startswith("c_"): seen.append((e[2:], type(a).__name__, getattr(a,'__name__',None), type(getattr(a,'__self__',None)).__name__))
class D(dict): pass
class L(list): pass
def run(label,f):
    seen.clear()
    sys.setprofile(hook)
    try: f()
    except Exception as e: pass
    sys.setprofile(None)
    print(label, [s for s in seen if s[2]!='setprofile'])
l=[]; b=[].append; d={'a':1}
import functools, operator
run("method", lambda: l.append(1))
run("bound", lambda: b(1))
run("unbound", lambda: list.append(l,1))
run("unbound noarg", lambda: list.append())
run("wrapper", lambda: int.__add__(1,2))
run("methwrap", lambda: (1).__add__(2))
run("func", lambda: len(l))
run("raise", lambda: l.index(99))
run("raise unbound", lambda: list.index(l, 99))
run("type", lambda: int(3))
run("kw", lambda: l.sort(key=None))
run("kw unbound", lambda: list.sort(l, key=None))
run("ex", lambda: l.append(*[1]))
run("ex unbound", lambda: list.append(*[l,1]))
run("ex func", lambda: len(*[l]))
run("ex kw", lambda: l.sort(**{'key':None}))
run("classm", lambda: dict.fromkeys([1]))
run("static", lambda: str.maketrans({}))
run("sub", lambda: L([2,1]).sort())
run("descr wrong", lambda: list.append(1,2))
run("partial", lambda: functools.partial(len,l)())
run("map", lambda: list(map(len,[l])))
run("new", lambda: object.__new__(object))
pattern = re.compile("a")
run("match", lambda: pattern.match("a"))
run("str", lambda: "a,b".split(","))
run("join", lambda: ",".join(["a"]))
run("int", lambda: (5).bit_length())
class A(list):
    def append(self,x): super().append(x)
    def __init__(self): super().__init__()
run("super app", lambda: A().append(1))
def loop():
    for i in range(3): l.append(i); len(l); l.pop()
for _ in range(20): loop()
run("warm", loop)
print(str.maketrans.__self__, bytes.maketrans.__self__, dict.fromkeys.__self__,
      int.__new__.__self__)
