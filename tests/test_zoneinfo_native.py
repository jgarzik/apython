"""The native _zoneinfo: offsets, folds, TZ strings, caches and refusals."""
import zlib


def hh(x):
    return zlib.crc32(repr(x).encode())


import zoneinfo, _zoneinfo, pickle, copy, io, weakref, gc, sys
from datetime import *
Z=zoneinfo.ZoneInfo
print(Z is _zoneinfo.ZoneInfo, Z.__mro__, Z.__module__, _zoneinfo.__doc__)
a=Z("Europe/London"); b=Z("America/New_York")
print(repr(a),str(a),a.key,a is Z("Europe/London"), a is Z(key="Europe/London"))
for z in (a,b,Z("UTC"),Z("Australia/Lord_Howe"),Z("Europe/Dublin"),Z("Africa/Casablanca"),Z("Asia/Tehran"),Z("America/Sao_Paulo")):
    n=0
    for y in (2,1850,1900,1916,1945,1970,1999,2007,2023,2024,2037,2038,2100,9998):
        for m in (1,3,4,6,10,11,12):
            for d in (1,5,26,28):
                for h in (0,1,2,3,23):
                    for f in (0,1):
                        x=datetime(y,m,d,h,30,fold=f,tzinfo=z)
                        n=hh((n,str(x.utcoffset()),str(x.dst()),x.tzname()))
                        u=z.fromutc(x.replace(fold=0))
                        n=hh((n,str(u),u.fold))
    print(z,n)
    print(time(1,tzinfo=z).utcoffset(),time(1,tzinfo=z).dst(),time(1,tzinfo=z).tzname())
def t(f):
    try: print(f())
    except Exception as e: print(type(e).__name__,e,repr(e.__context__))
for g in (lambda:Z(),lambda:Z(1),lambda:Z("x/y"),lambda:Z("../x"),lambda:Z("a",b=1),lambda:Z("a","b"),lambda:Z.no_cache(),lambda:Z.no_cache("UTC"),lambda:Z.no_cache("UTC") is Z("UTC"),lambda:Z.from_file(),lambda:Z.from_file(io.BytesIO(b"")),lambda:Z.from_file(3),lambda:Z.clear_cache(3),lambda:Z.clear_cache(only_keys=3),lambda:Z.clear_cache(only_keys=["UTC",3]),lambda:Z.clear_cache(),lambda:Z._unpickle(),lambda:Z._unpickle("UTC"),lambda:Z._unpickle("UTC",1) is Z("UTC"),lambda:Z._unpickle("UTC","x"),lambda:Z._unpickle("UTC",0) is Z("UTC"),
  lambda:a.utcoffset(),lambda:a.utcoffset(3),lambda:a.utcoffset(dt=3),lambda:a.utcoffset(date.min),lambda:a.utcoffset(1,2),lambda:a.utcoffset(None),lambda:a.dst(None),lambda:a.tzname(None),lambda:a.fromutc(3),lambda:a.fromutc(),lambda:a.fromutc(datetime.min),lambda:a.fromutc(datetime.min.replace(tzinfo=a)),lambda:b.fromutc(datetime.min.replace(tzinfo=b)),lambda:Z("Asia/Tokyo").fromutc(datetime.max.replace(tzinfo=Z("Asia/Tokyo"))),
  lambda:Z.__new__(Z,"UTC"),lambda:Z.__new__(int,"UTC"),lambda:Z.__new__(),lambda:a.__reduce__()[1],lambda:pickle.loads(pickle.dumps(a)) is a,lambda:copy.copy(a) is a,lambda:copy.deepcopy(Z.no_cache("UTC")) is Z("UTC"),lambda:setattr(a,'key',1),lambda:setattr(a,'zz',1),lambda:setattr(Z,'zz',1),lambda:sorted(vars(Z)),lambda:a.__init_subclass__(),lambda:a=="x",lambda:hash(a)==hash(a)):
    t(g)
class S(Z): pass
s=S("UTC"); print(s,repr(s),s is S("UTC"),"_weak_cache" in vars(S)); s.x=1
r=weakref.ref(s); del s; gc.collect(); print(r())
class DT(datetime): pass
print(repr(DT(2024,10,27,0,30,tzinfo=timezone.utc).astimezone(a)), repr(DT(2024,10,27,1,30,tzinfo=timezone.utc).astimezone(a)))
import struct
def tzif(tz,utc=(),idx=(),off=((0,0,0),),names=b"AAA\0BBB\0"):
    v1=b"TZif2"+b"\0"*15+struct.pack(">6l",0,0,0,0,1,4)+struct.pack(">lbb",0,0,0)+b"AAA\0"
    v2=b"TZif2"+b"\0"*15+struct.pack(">6l",0,0,0,len(utc),len(off),len(names))+b"".join(struct.pack(">q",u) for u in utc)+bytes(idx)+b"".join(struct.pack(">lbb",*o) for o in off)+names
    return io.BytesIO(v1+v2+b"\n"+tz+b"\n")
for s in ("AAA0","AAA","AAA+3BBB","AAA3BBB,M3.2.0,M11.1.0","AAA3BBB2:30,M3.2.0/-2,M11.1.0/167","AAA3BBB,J60,J300/3:04:05","AAA3BBB,59/0,0","<+03>-3","<+03-3","<>3","A1","AAA25","AAA24:59:59","AAA3BBB,M13.1.1,J3","AAA3BBB,M3.6.0,J3","AAA3BBB,M3.2.7,J3","AAA3BBB,J0,J3","AAA3BBB,366,J3","AAA3BBB,J3","AAA3BBB,J3,J4,","AAA3BBB,J3,J4/168","AAA3BBB,J3,J4/1:2","AAA-3:00:01","BBB-1AAA,M10.5.0,M3.5.0/1","","\x00","AAA3BBB,M1.5.6/0,M12.5.0","BBB0AAA-1,M3.5.0/1,M10.5.0"):
    t(lambda: Z.from_file(tzif(s.encode())).utcoffset(None))
    try:
        z=Z.from_file(tzif(s.encode()),"q")
        datetime(2000,1,1,tzinfo=z).utcoffset()
    except Exception as e: continue
    n=0
    for y in (1,1999,2000,2023,2024,2100):
        for m in range(1,13):
            for d in (1,2,14,26,28):
                for h in (0,2,5):
                    for f in (0,1):
                        x=datetime(y,m,d,h,30,fold=f,tzinfo=z)
                        n=hh((n,str(x.utcoffset()),str(x.dst()),x.tzname()))
                        if y>1:
                            u=z.fromutc(x.replace(fold=0)); n=hh((n,str(u),u.fold))
    print(s,n)
t(lambda: Z.from_file(tzif(b"",(0,10),(0,2),((3600,1,0),)))); t(lambda: Z.from_file(tzif(b"",(),(),())))
for z in (Z.from_file(tzif(b"",(0,10**6),(0,1),((3600,1,0),(0,0,4)))),Z.from_file(tzif(b"",(0,10**6),(1,0),((3600,1,0),(0,0,4))),key="k"),Z.from_file(tzif(b"CCC-5",(0,),(0,),((3600,1,0),)))):
    print(z.key, str(z)[:20], z.tzname(None), [ (str(x.utcoffset()),str(x.dst()),x.tzname(),str(z.fromutc(x)),z.fromutc(x).fold) for x in (datetime(1960,1,1,tzinfo=z),datetime(1970,1,1,0,30,tzinfo=z),datetime(1970,1,1,0,30,tzinfo=z,fold=1),datetime(1970,1,1,1,30,tzinfo=z),datetime(1970,1,12,13,50,tzinfo=z),datetime(1970,1,12,14,50,fold=1,tzinfo=z),datetime(2020,1,1,tzinfo=z))])
t(lambda: pickle.dumps(z))
class F:
    def __init__(s,f): s.f=f
    def toordinal(s): return 738000
    hour=3; minute=4; second=5; year=2021; fold=0