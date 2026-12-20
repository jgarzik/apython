"""Keywords to the constructors of built-in types, max, min and int.from_bytes."""
import os,sys,io
def t(f,*a,**k):
    try: r=f(*a,**k)
    except Exception as e: print(type(e).__name__,ascii(str(e)))
    else: print("ok" if " at 0x" in ascii(r) else ascii(r)[:100] if not isinstance(r,(io.StringIO,io.BytesIO)) else ascii(r.getvalue()))
t(lambda: list(zip([1],[1,2],strict=1))); t(lambda: list(zip([1],[1,2],strict=0))); t(lambda: list(zip([1],[1,2],strict="")))
class B:
    def __bool__(self): raise ValueError("b")
t(zip,[1],strict=B()); t(zip,strict=True,bogus=1)
t(int,"11",base=2); t(int,base=2); t(int,"11",2,base=2); t(int,x="1"); t(int,5,**{}); t(int,"z",base=36,foo=1)
t(complex,real=1,imag=2); t(complex,imag=2); t(complex,1,imag=3); t(complex,1,real=2); t(complex,1,2,3); t(complex,1,2,imag=3)
class I(int): pass
class C(complex): pass
t(I,"11",base=2); t(C,real=1,imag=2); t(C,foo=1)
p=property(lambda s:1,doc="D"); print(p.__doc__, p.fset); t(property,1,fget=2); t(property,1,2,3,4,5); t(property,1,2,3,4,doc=5)
class P(property): pass
t(P,bogus=1); print(P(doc="q").__doc__); t(P,1,fget=1)
t(str,object=5); t(str,b"a",encoding="ascii"); t(str,b"\xff",errors="ignore"); t(str,b"\xff","ascii",errors="ignore"); t(str,encoding="ascii"); t(str,errors="x"); t(str,1,2,3,4); t(str,1,object=1); t(str,b"a",foo=1)
t(io.BytesIO,initial_bytes=b"a"); t(io.BytesIO,b"a",initial_bytes=b"a"); t(io.BytesIO,1,2); t(io.BytesIO,b"a",foo=1); t(io.BytesIO,None)
t(io.StringIO,initial_value="a\r\n",newline=None); t(io.StringIO,"a",newline=""); t(io.StringIO,"a",initial_value="b"); t(io.StringIO,1,2,3); t(io.StringIO,foo=1); t(io.StringIO,newline="x"); t(io.StringIO,5)
t(memoryview); t(memoryview,1,2); t(memoryview,b"a",object=1); t(lambda: memoryview(object=b"ab").tobytes()); t(memoryview,foo=1)
t(max,[1,-3],key=abs); t(min,[1,-3],key=None); t(max,[],default=None); t(max,[],default=7,key=abs); t(max,foo=1); t(max,[1],foo=1); t(max,[1],key=1,default=2,foo=3); t(max,1,2,default=1); t(min,key=abs); t(max,1,-5,key=abs)
t(int.from_bytes,b"\xff\x01",byteorder="little"); t(int.from_bytes,bytes=b"\xff",signed=True); t(int.from_bytes,bytes=b"\xff",byteorder="big",signed=0); t(int.from_bytes,b"a","x"); t(int.from_bytes,b"a",byteorder="x"); t(int.from_bytes,b"a",byteorder=1); t(int.from_bytes,signed=True); t(int.from_bytes,b"a","big",True); t(int.from_bytes,b"a",foo=1); t(int.from_bytes,b"a",signed=B()); t(int.from_bytes); t(int.from_bytes,bytes=[1,2])
t(sys.set_asyncgen_hooks,foo=1); t(sys.set_asyncgen_hooks,firstiter=None,finalizer=None); t(sys.set_asyncgen_hooks,None,firstiter=1); t(sys.set_asyncgen_hooks,1); t(sys.set_asyncgen_hooks,finalizer=3)
def f(x): pass
sys.set_asyncgen_hooks(f,finalizer=f); print(sys.get_asyncgen_hooks().finalizer is f); sys.set_asyncgen_hooks(None,None)
import operator
t(operator.call,foo=len); t(operator.call); t(operator.call,dict,a=1); t(operator.call,int,'11',base=2)
