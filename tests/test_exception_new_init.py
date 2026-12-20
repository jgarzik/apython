"""An exception class with a __new__ of its own still runs the inherited __init__, which reads the keywords."""
def t(f,*a,**k):
    try: r=f(*a,**k); print(ascii(r),getattr(r,'args',None),getattr(r,'name','-'))
    except Exception as e: print(type(e).__name__,e)
class N(AttributeError):
    def __new__(c,*a,**k): return super().__new__(c)
t(N,1,name='x'); t(N,1,foo=2)
class V(ValueError):
    def __new__(c,*a,**k): return super().__new__(c,'q')
t(V,1); t(V,1,foo=2)
class O(OSError):
    def __new__(c,*a,**k): return super().__new__(c,5,'z')
t(O,1); t(O,1,2); t(O,1,foo=2)
class G(ExceptionGroup):
    def __new__(c,*a,**k): return super().__new__(c,'m',[ValueError()])
t(G,1); t(G,1,foo=1)
class U(UnicodeDecodeError):
    def __new__(c,*a): return super().__new__(c)
t(U,'a'); t(U,'utf-8',b'a',0,1,'r')
class S(StopIteration):
    def __new__(c,*a): return super().__new__(c)
t(lambda:S(4).value)
class X(SystemExit):
    def __new__(c,*a): return super().__new__(c)
t(lambda:X(4).code)
class Y(SyntaxError):
    def __new__(c,*a): return super().__new__(c)
t(lambda:Y('m',('f',1,2,'t')).lineno)
class K(KeyError):
    def __new__(c,*a): return 5
t(K,1)
for E in (AttributeError,NameError,UnboundLocalError,ImportError,ModuleNotFoundError,ValueError,OSError,StopIteration):
    t(E,foo=1); t(E,1,name='a',obj=2); t(E,1,name='a',path=2); t(E,name=1,a=1,b=1,c=1); t(E.__new__,E,name=1); t(E.__new__,E,2,foo=1)
    t(E().__init__,foo=1); t(E().__init__,name=1,a=1,b=1,c=1)
    e=E('a'); t(e.__init__,'z'); print(e.args)
try:
    class A(object,foo=1): pass
except TypeError as e: print(e)
t(object.__init_subclass__,1); t(object.__init_subclass__,x=1)
import array,functools,_struct
print('__init__' in array.array.__dict__, '__new__' in functools.partial.__dict__)
class A(array.array):
    def __init__(s,*a,z=1): super().__init__()
t(A,'i',[1],z=3)
m=memoryview(b'a'); print(repr(m)[:13]); m.release(); print(repr(m)[:22])
t(_struct.Struct); t(_struct.Struct,'i',2); t(_struct.Struct,'i',format=2); t(_struct.Struct,1); t(_struct.Struct,b=1)
t(staticmethod); t(classmethod,1,2); t(classmethod,a=1)
from collections import defaultdict
d=defaultdict(int); del d.default_factory; print(d.default_factory,d); t(lambda:d[1]); d.default_factory=list; print(d[2])
class D(defaultdict):
    def __init__(s): pass
print(D(),D().default_factory); t(lambda:D()[1]); print(defaultdict.default_factory)
e=UnicodeDecodeError('utf-8',b'a',0,1,'r'); t(e.__init__,1); t(e.__init__,'x',b'q',0,1,'z'); print(e.args)
e=SyntaxError(); t(e.__init__,'m',['f',1,2,'t']); print(e.args); t(e.__init__,'m',(1,)); t(e.__init__,'m',iter(('f',1,2,'t')))
