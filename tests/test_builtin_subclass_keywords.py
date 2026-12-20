"""A subclass of a built-in type hands its keywords to the base's constructor by name."""
import io,datetime,decimal,collections,array,functools,itertools,random,struct,threading,zlib,fractions
def t(n,f,*a,**k):
    try: r=f(*a,**k)
    except Exception as e: print(n,type(e).__name__,ascii(str(e)))
    else:
        try: x=ascii(r)
        except Exception as e: x="repr "+type(e).__name__
        print(n,x[:80] if " at 0x" not in x else "ok")
def mk(b):
    class K(b): pass
    class N(b):
        def __new__(c,*a,**k): return super().__new__(c,*a,**k)
    class I(b):
        def __init__(s,*a,**k): super().__init__(*a,**k)
    class X(b):
        def __init__(s,*a,**k): pass
    return K,N,I,X
for b,cases in ((complex,[((),dict(imag=2)),((1,),dict(imag=3)),((),dict(foo=1))]),(int,[(("11",),dict(base=2)),((),dict(foo=1))]),(str,[((b"a",),dict(encoding="ascii")),((),dict(errors="x")),((),dict(foo=1))]),(bytes,[(("a",),dict(encoding="ascii")),((),dict(source=b"x")),((),dict(foo=1))]),(bytearray,[(("a",),dict(encoding="ascii")),((),dict(source=b"x")),((),dict(foo=1))]),(float,[((),dict(x=1))]),(list,[((),dict(iterable=[1])),(([1],),{})]),(tuple,[((),dict(iterable=[1]))]),(set,[((),dict(iterable=[1]))]),(frozenset,[((),dict(iterable=[1]))]),(dict,[((),dict(a=1)),(({1:2},),dict(b=1))]),(enumerate,[(([1],),dict(start=3)),((),dict(iterable=[1])),(([1],),dict(foo=1))]),(zip,[(([1],),dict(strict=True)),(([1],),dict(foo=1))]),(reversed,[(([1],),dict(foo=1))]),(map,[((abs,[1]),dict(foo=1))]),(filter,[((None,[1]),dict(foo=1))]),(property,[((),dict(doc="a")),((),dict(foo=1))]),(super,[((),dict(foo=1))]),(datetime.date,[((1,2),dict(day=3)),((1,2,3),dict(foo=1))]),(datetime.datetime,[((1,2,3),dict(minute=3)),((1,2,3),dict(foo=1))]),(datetime.timedelta,[((),dict(hours=3)),((),dict(foo=1))]),(datetime.time,[((),dict(minute=3)),((),dict(foo=1))]),(decimal.Decimal,[((),dict(value=3)),((),dict(foo=1))]),(collections.deque,[(([1,2],),dict(maxlen=1)),((),dict(foo=1))]),(collections.OrderedDict,[((),dict(a=1))]),(collections.defaultdict,[((int,),dict(a=1))]),(array.array,[(("i",),dict(foo=1))]),(functools.partial,[((print,),dict(a=1))]),(io.StringIO,[(("a",),dict(newline="")),((),dict(foo=1))]),(io.BytesIO,[((),dict(initial_bytes=b"a")),((),dict(foo=1))]),(itertools.count,[((1,),dict(step=2)),((),dict(foo=1))]),(itertools.repeat,[((1,),dict(times=2)),((1,),dict(foo=1))]),(itertools.chain,[((),dict(foo=1))]),(itertools.islice,[(([1],2),dict(foo=1))]),(itertools.groupby,[(([1],),dict(key=None)),(([1],),dict(foo=1))]),(itertools.zip_longest,[(([1],),dict(fillvalue=None)),(([1],),dict(foo=1))]),(itertools.product,[(([1],),dict(repeat=2)),(([1],),dict(foo=1))]),(itertools.accumulate,[(([1],),dict(initial=2)),(([1],),dict(foo=1))]),(random.Random,[((),dict(x=1)),((),dict(foo=1))]),(struct.Struct,[((),dict(format="i")),(("i",),dict(foo=1))]),(OSError,[((1,"a"),dict(foo=1))]),(ImportError,[((),dict(name="a")),((),dict(foo=1))]),(AttributeError,[((),dict(name="a",obj=1)),((),dict(foo=1))]),(StopIteration,[((1,),dict(foo=1))]),(ValueError,[((1,),dict(foo=1))]),(object,[((),dict(foo=1)),((1,),{})]),(threading.local,[((),dict(foo=1)),((1,),{})]),(type,[(("A",(),{}),dict(foo=1))]),(slice,[]),(memoryview,[((),dict(object=b"a"))]),(fractions.Fraction,[((),dict(numerator=3)),((),dict(foo=1))])):
    try: L=[b,*mk(b)]
    except TypeError as e: print(b.__name__,"nosub",e); L=[b]
    for i,c in enumerate(L):
        for a,k in cases: t(f"{b.__module__}.{b.__name__}{'BKNIX'[i]} {a!r} {k!r}"[:70],c,*a,**k)
