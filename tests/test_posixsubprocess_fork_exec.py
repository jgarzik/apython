# _posixsubprocess.fork_exec(): what it refuses and how it says so, and what the
# child does with each argument, read from its error pipe.  The child is a
# vfork() of the interpreter unless it has Python to run or an id to change to.
import _posixsubprocess as P, os, sys, signal
print(sorted(k for k in P.__dict__ if k not in ("__loader__","__spec__","__file__")), P.__doc__)
f=P.fork_exec; print(f, f.__text_signature__, f.__name__, f.__module__); print(f.__doc__)
N="args executable_list close_fds pass_fds cwd env p2cread p2cwrite c2pread c2pwrite errread errwrite errpipe_read errpipe_write restore_signals call_setsid pgid_to_set gid extra_groups uid child_umask preexec_fn allow_vfork".split()
def go(label, read=True, **kw):
    r,w=os.pipe()
    d=dict(args=[b"true"],executable_list=[b"/bin/true"],close_fds=True,pass_fds=(),cwd=None,env=None,p2cread=-1,p2cwrite=-1,c2pread=-1,c2pwrite=-1,errread=-1,errwrite=-1,errpipe_read=r,errpipe_write=w,restore_signals=True,call_setsid=False,pgid_to_set=-1,gid=None,extra_groups=None,uid=None,child_umask=-1,preexec_fn=None,allow_vfork=True)
    d.update(kw)
    if "pass_fds" not in kw: d["pass_fds"]=(w,)
    sys.stdout.flush()
    try:
        pid=f(*[d[n] for n in N])
    except BaseException as e:
        print(label,"->",type(e).__name__,e); os.close(r); os.close(w); return
    os.close(w); data=b""
    while True:
        x=os.read(r,1000)
        if not x: break
        data+=x
    os.close(r)
    print(label,"->",data,os.waitpid(pid,0)[1])
for a in ((),(1,),tuple(range(22)),tuple(range(24))):
    try: f(*a)
    except Exception as e: print(type(e).__name__,e)
try: f(*range(23),x=1)
except Exception as e: print(type(e).__name__,e)
class NL:
    def __len__(self): return 2
    def __getitem__(self,i): return [b"/bin/true",b"x"][i]
class Boom:
    def __bool__(self): raise KeyError("b")
class FP:
    def __fspath__(self): return "/tmp"
class FB:
    def __fspath__(self): return 5
go("ok"); go("fork",allow_vfork=False)
for n in ("p2cread","p2cwrite","c2pread","c2pwrite","errread","errwrite","errpipe_read","errpipe_write","pgid_to_set","child_umask"):
    for v in ("x",None,1<<40,1<<70,1.5): go(f"{n}={v!r}",**{n:v})
for n in ("close_fds","restore_signals","call_setsid","allow_vfork"): go(n,**{n:Boom()})
for v in ([],None,(1.5,),("a",),(3,2),(-1,),(1<<40,),(3,3),(True,)): go(f"pass_fds={v!r}",pass_fds=v)
for v in (None,5,"abc",b"abc",["a"],[b"a\0b"],[5],(x for x in "a"),NL(),[],{"a":1}): go(f"exes={type(v).__name__} {v if isinstance(v,(list,str,bytes)) else ''}",executable_list=v)
for v in (5,"abc",b"abc",["a"],["a\0b"],[b"a\0b"],[5],(x for x in "a"),NL(),[],[FP()],[FB()],["\ud800"],["\udc80"]): go(f"args={type(v).__name__} {v if isinstance(v,list) and not (v and isinstance(v[0],(FP,FB))) else ''}".encode("utf-8","backslashreplace"),args=v)
for v in (5,"abc",["a=b"],[b"a=b"],[b"a\0"],[],NL()): go(f"env={type(v).__name__} {v if isinstance(v,list) else ''}",env=v)
for v in (5,"/tmp",b"/tmp",FP(),FB(),"/nope","a\0b",[]): go(f"cwd={type(v).__name__}",cwd=v)
for v in ((),[],5,["a"],[1<<40],[-1],[-2],[0]*70000,[1.5]): go(f"groups={str(v)[:20]}",extra_groups=v)
for n in ("uid","gid"):
    for v in ("a",1.5,-1,-2,1<<32,1<<70,(1<<32)-1,[]): go(f"{n}={v!r}",**{n:v})
go("uid self",uid=os.getuid()); go("gid self",gid=os.getgid())
go("missing",executable_list=[b"/nope/a",b"/nope/b"]); go("noexec",executable_list=[b"/nope/a",b"/etc/passwd",b"/nope/b"]); go("dir",executable_list=[b"/"])
go("close bad",p2cwrite=999); go("dup bad",p2cread=999); go("pgid bad",pgid_to_set=999999); go("pgid 0",pgid_to_set=0); go("setsid",call_setsid=True)
go("errpipe low",errpipe_write=2); go("errpipe low noclose",errpipe_write=-1,close_fds=False)
def bad(): raise ValueError("x")
def pre(): print("in preexec", signal.getsignal(signal.SIGPIPE)); sys.stdout.flush()
go("preexec",preexec_fn=pre); go("preexec bad",preexec_fn=bad); go("preexec no",preexec_fn=5)
os.register_at_fork(before=lambda: print("before",flush=True),after_in_parent=lambda: print("parent",flush=True) if 0 else None,after_in_child=lambda: print("child",flush=True))
go("hooks none"); go("hooks fork",allow_vfork=False); go("hooks",preexec_fn=lambda: None)
import gc; gc.enable(); go("gc",preexec_fn=lambda: print("gc",gc.isenabled(),flush=True)); print(gc.isenabled())
