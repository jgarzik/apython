# os.execv(), os.execve() and posix_spawn(): how many arguments and how large an
# environment they take (as much as the kernel does), and what is refused.
import os,sys
def go(l,f,*a):
    sys.stdout.flush()
    p=os.fork()
    if p==0:
        try: f(*a)
        except BaseException as e: print(l,type(e).__name__,ascii(str(e))[:150],flush=True)
        os._exit(3)
    print(l,os.waitpid(p,0)[1],flush=True)
big=["x"]*5000
E=dict(("K%d"%i,"v"*200) for i in range(3000))
class FP:
    def __fspath__(self): return "/bin/true"
class M:
    def keys(self): return ["A"]
    def values(self): return [b"B"]
    def items(self): return [("A","B")]
    def __getitem__(self,k): return "B"
    def __len__(self): return 1
go("many",os.execv,"/bin/sh",["sh","-c","echo $#"]+big)
go("bigenv",os.execve,"/bin/sh",["sh","-c","echo ${#K2999}"],E)
go("map",os.execve,"/bin/sh",["sh","-c","echo $A"],M())
for v in (5,[],(),[""],["a\0b"],[5],[b"true"],[FP()],{"a":1},"abc",None,(x for x in "ab"),["\ud800"],["\udc80"]): 
    go("argv %s"%ascii(v)[:20],os.execv,"/bin/true",v); go("argve %s"%ascii(v)[:20],os.execve,"/bin/true",v,{})
for v in (5,[],None,{5:"a"},{"a":5},{"a=b":"c"},{"":"c"},{"a\0":"c"},{"a":"\0"},{b"a":b"c"},{"=a":"c"},{FP():"x"},{"a":"\ud800"}): go("env %s"%ascii(v)[:20],os.execve,"/bin/true",["true"],v)
for v in (5,FP(),b"/bin/true","\ud800","/nope",None): go("path %s"%type(v).__name__,os.execv,v,["true"]); go("pathe %s"%type(v).__name__,os.execve,v,["true"],{})
for v in (big,[],5,["a\0"]):
  for s in (os.posix_spawn,os.posix_spawnp):
    try:
        p=s("/bin/true",v,{}); print("spawn",os.waitpid(p,0)[1])
    except Exception as e: print("spawn",type(e).__name__,e)
p=os.posix_spawn("/bin/sh",["sh","-c","echo ${#K2999}"],E); os.waitpid(p,0)
