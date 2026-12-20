"""A name with a NUL in it is not the name that comes before the NUL."""
import sys
def t(label, f, *a, **k):
    try: r = f(*a, **k)
    except Exception as e: print(label, type(e).__name__)
    else: print(label, "ok", ascii(r)[:80])
import datetime, csv, io, zlib, hashlib, collections, decimal, json, itertools, operator, re, os, subprocess, contextvars, array, struct, time, random, functools, bisect, heapq, pickle
N="\0x"
C = {
 "td": (datetime.timedelta, (), "days", 1), "date": (datetime.date, (1,1), "day", 1),
 "pickle": (pickle.dumps, (1,), "protocol", 2), "loads": (pickle.loads, (b"N.",), "encoding", "ascii"),
 "dec": (decimal.Context, (), "prec", 5), "deq": (collections.deque, ((),), "maxlen", 5),
 "print": (print, (), "end", ""), "sorted": (sorted, ([1],), "reverse", True), "max": (max, ([1],), "default", 1),
 "int": (int, ("11",), "base", 2), "str": (str, (b"a",), "encoding", "ascii"), "sum": (sum, ([1],), "start", 2),
 "split": ("a b".split, (), "sep", " "), "enum": (enumerate, ([1],), "start", 3), "open": (open, ("/dev/null",), "mode", "r"),
 "zc": (zlib.compress, (b"a",), "level", 1), "sha": (hashlib.sha256, (b"a",), "usedforsecurity", True),
 "re": (re.compile("a").sub, ("b","a"), "count", 1), "round": (round, (1.5,), "ndigits", 1),
 "tobytes": ((5).to_bytes, (2,), "byteorder", "big"), "bis": (bisect.bisect, ([1],1), "lo", 0),
 "repeat": (itertools.repeat, (1,), "times", 2), "count": (itertools.count, (1,), "step", 2), "stat": (os.stat, ("/",), "follow_symlinks", True),
 "compile": (compile, ("1","a","eval"), "flags", 0), "csv": (csv.reader, ([],), "delimiter", ","),
 "dt": (datetime.datetime, (1,1,1), "hour", 2), "strio": (io.StringIO, ("a",), "newline", "\n"), "bio": (io.BytesIO, (), "initial_bytes", b"a"),
 "pow": (pow, (2,), "exp", 2), "sort": ([1].sort, (), "reverse", True), "nt": (collections.OrderedDict().move_to_end, (1,), "last", True),
 "zip": (zip, ([1],), "strict", True), "group": (itertools.groupby, ([1],), "key", None), "bytes": (bytes, ("a",), "encoding", "ascii"),
 "dec2": (b"a".decode, (), "encoding", "ascii"), "splitl": ("a".splitlines, (), "keepends", True), "exp": ("a".expandtabs, (), "tabsize", 2),
 "imp": (__import__, ("os",), "level", 0), "imperr": (ImportError, (), "name", "a"), "prop": (property, (), "doc", "a"),
 "super": (memoryview, (), "object", b"a"), "cast": (memoryview(b"a").cast, (), "format", "B"),
}
for which,(f,a,n,v) in C.items():
    t(which+" nul", f, *a, **{n+N:v})
    t(which+" both", f, *a, **{n:v, n+N:v})

import sys, types, io, collections, datetime, decimal, re, functools, itertools, weakref, operator, contextvars, csv, array, struct, pickle, random, threading, _thread, os, symtable, ssl, hashlib, zlib, sqlite3, socket, select, asyncio, string, warnings, xml.etree.ElementTree as ET
def g(): yield
async def co(): pass
async def ag(): yield
class C:
    __slots__=("a",)
class D: pass
class E(Exception): pass
try: 1/0
except Exception as e: tb=e.__traceback__
c=co(); fr=sys._getframe()
objs=[1,1.5,1j,"s",b"b",[],(),{},set(),None,True,...,NotImplemented,g,g(),c,ag(),C(),C,D(),D,E(),E,tb,fr,g.__code__,len,[].append,list.append,list.__add__,[].__add__,type,object,int,property(),classmethod(g),staticmethod(g),C.a,type.__dict__["__name__"] if "__name__" in type.__dict__ else 0,int.real,list[int],int|str,slice(1),range(3),memoryview(b"a"),bytearray(),sys,os,io.StringIO(),io.BytesIO(),open("/dev/null"),open("/dev/null","rb"),datetime.datetime(1,1,1),datetime.timedelta(1),datetime.date(1,1,1),datetime.time(1),datetime.timezone.utc,decimal.Decimal(1),decimal.getcontext(),re.compile("a"),re.match("a","a"),functools.partial(len),functools.lru_cache(g),itertools.count(),itertools.chain(),collections.deque(),collections.OrderedDict(),collections.defaultdict(),weakref.ref(D),contextvars.ContextVar("x"),contextvars.copy_context(),csv.reader([]),csv.excel,array.array("i"),struct.Struct("i"),random.Random(),threading.local(),_thread.allocate_lock(),_thread.RLock(),os.stat("/"),sys.version_info,sys.flags,symtable.symtable("a","a","exec")._table,hashlib.sha256(),zlib.compressobj(),socket.socket(),select.epoll(),OSError(1,"a"),ImportError(),SyntaxError("a"),UnicodeDecodeError("a",b"a",0,1,"a"),StopIteration(),KeyError(),SystemExit(),NameError(),AttributeError(),ExceptionGroup("a",[E()]),ET.Element("a"),sqlite3.connect(":memory:"),types.SimpleNamespace(a=1),types.MappingProxyType({}),types.CellType(1),types.GenericAlias(int,int),super(D,D()),enumerate([]),zip(),map(len,[]),reversed([]),iter([]),asyncio.Event(),warnings.catch_warnings(),pickle.Pickler(io.BytesIO()),operator.itemgetter(1),string.Template("a")]
c.close()
bad=0
for o in objs:
    n=set(dir(o))|{"__dict__","__class__","__doc__","__name__","__module__","__qualname__","__mro__","__bases__"}
    for a in sorted(n):
        for s in (a+"\0x", a+"\0"):
            try: getattr(o,s)
            except AttributeError: pass
            except Exception as e: print("exc",type(o).__name__,ascii(s),type(e).__name__); bad+=1
            else: print("has",type(o).__name__,ascii(s)); bad+=1
        try: setattr(o,a+"\0x",1)
        except (AttributeError,TypeError): pass
        except Exception as e: print("set",type(o).__name__,a,type(e).__name__)
        else:
            try: delattr(o,a+"\0x")
            except Exception as e: print("del",type(o).__name__,a,type(e).__name__)
print("bad",bad)
