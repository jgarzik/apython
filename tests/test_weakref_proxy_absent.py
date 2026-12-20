"""A proxy has the attributes its referent has, and not the slots of the proxy
type."""
import weakref

class F(float): pass
class L:
    def __len__(self): return 3
f=F(1.5); p=weakref.proxy(f); l=L(); q=weakref.proxy(l)
print([n for n in dir(weakref.ProxyType) if hasattr(p,n) and not hasattr(f,n)])
print([n for n in dir(weakref.ProxyType) if hasattr(q,n) and not hasattr(l,n)])
print([n for n in dir(weakref.CallableProxyType)
       if hasattr(weakref.proxy(L), n) and not hasattr(L, n)])
class G:
    x=1
    def __getattr__(self,n):
        if n=="boom": raise KeyError(n)
        raise AttributeError("no "+n)
g=G(); r=weakref.proxy(g)
for pr in (p,q,r):
    for n in ("x","__next__","nope","boom","__class__","__iter__"):
        print(n, hasattr(pr,n) if n!="boom" else "", end=" ")
        try: print(getattr(pr,n,"default"))
        except Exception as e: print(type(e).__name__,e)
        try: getattr(pr,n)
        except Exception as e: print(type(e).__name__,e, getattr(e,"name",None))
for n in ("__len__","__iter__"):
    try: print(getattr(r,n))
    except AttributeError as e: print(e)
try: p.nope
except AttributeError as e: print(e, e.name, type(e.obj).__name__)
def hot():
    k=0
    for i in range(2000):
        try: p.__next__
        except AttributeError: k+=1
    return k
print(hot(), p.real, p+1, len(q), isinstance(p,float))
s={1,2}; u=weakref.proxy(s); print(sorted(u), len(u), 1 in u, u.union([3]), hasattr(u,"__next__"), hasattr(u,"__iter__"), bool(u))
del s
try: u.x
except ReferenceError as e: print(e)
