"""Keywords to built-in functions: bound by name, and refused as CPython words it."""
import os,sys,io
def t(f,*a,**k):
    try: r=f(*a,**k)
    except Exception as e: print(type(e).__name__,ascii(str(e)))
    else: print("ok" if " at 0x" in ascii(r) else ascii(r)[:100] if not isinstance(r,(io.StringIO,io.BytesIO)) else ascii(r.getvalue()))
fd=os.open("/dev/null",os.O_RDONLY)
t(lambda: os.fstat(fd=fd).st_mode)
t(lambda: sorted(os.listdir(path="/"))==sorted(os.listdir("/")))
t(lambda: len(list(os.scandir(path="/")))>0)
t(os.fspath,path="x"); t(os.system,command="true"); t(os.WEXITSTATUS,status=256); t(os.close,fd=fd); t(os.close,fd=fd)
t(os.close,fd,fd=1); t(os.close); t(os.close,1,2); t(os.truncate,"/nonexistent",length=3); t(os.truncate,length=3)
for x in (b"abcd",bytearray(b"abcd"),memoryview(b"abcd")):
    t(x.hex,sep=":"); t(x.hex,bytes_per_sep=2); t(x.hex,":",bytes_per_sep=2); t(x.hex,bytes_per_sep=2,sep="-"); t(x.hex,bytes_per_sep="a"); t(x.hex,sep=None)
t(bytes.hex,b"ab",sep=":"); t(bytes.hex,sep=":")
t(lambda: sys.getsizeof(object=1)==sys.getsizeof(1)); t(lambda: sys.getsizeof(1,default=3)==sys.getsizeof(1)); t(sys.getsizeof,obj=1)
t(os.stat,"/",bogus=1); t(compile,"1","a","eval",bogus=1); t(compile,"1","a","eval",flags=0,dont_inherit=True); t("a b".split,maxsplit=1); t((5).to_bytes,length=2,byteorder="little"); t("".split,sep="a",foo=1)
t(sorted,[2,1],key=None,reverse=1); t(sum,[1],start=3); t(print,"a",end="!\n",sep=""); t(enumerate,[1],start=2)
