# Every integer the os module takes: what has __index__ is one, what does not
# fit the C type is refused, and each kind of argument has its own words.
import warnings
warnings.simplefilter("ignore")
import os,sys,tempfile,fcntl,signal
class I:
    def __init__(s,v): s.v=v
    def __index__(s): return s.v
class Boom:
    def __index__(s): raise KeyError('boom')
d=tempfile.mkdtemp(); os.chdir(d); open('f','w').write('hello world')
def fresh():
    try: os.unlink('f')
    except OSError: pass
    x=os.open('f',os.O_RDWR|os.O_CREAT,0o644); os.write(x,b'hello world'); os.close(x)
    for i in range(3):
        try: os.fstat(i)
        except OSError: os.open('/dev/null',os.O_RDWR)
def fd(): return os.open('f',os.O_RDWR)
import io
OUT=io.StringIO()
W=[lambda v:v, I, lambda v:Boom(), lambda v:float(v), lambda v:str(v), lambda v:2**31, lambda v:-2**31-1, lambda v:2**64+v, lambda v:I(2**80), lambda v:None, lambda v:bool(v)]
N='plain index boom float str big31 low31 wrap64 index80 none bool'.split()
import re
def t(name,f):
    for n,w in zip(N,W):
        if n in SK.get(name,()): continue
        os.umask(0o22); os.chdir(d); fresh()
        try: r=f(w); r=repr(r)
        except BaseException as e: r=type(e).__name__+': '+str(e)
        OUT.write(' '.join((name,n,re.sub(r'\d{4,}','#',r)[:130]))+'\n')
SK={}
def withfd(g):
    def f(w):
        x=fd()
        try: return g(w,x)
        finally:
            try: os.close(x)
            except OSError: pass
    return f
# True is descriptor 1: let that be a file of this test's own, not whatever
# the output goes to.
STDOUT=fcntl.fcntl(1,fcntl.F_DUPFD,200)
own=os.open('own',os.O_RDWR|os.O_CREAT); os.dup2(own,1); os.close(own)
F={
'_close':withfd(lambda w,x:os.close(w(x))),'read':withfd(lambda w,x:os.read(w(x),5)),'readn':withfd(lambda w,x:os.read(x,w(3))),'write':withfd(lambda w,x:os.write(w(x),b'a')),
'lseek':withfd(lambda w,x:os.lseek(w(x),2,0)),'lseek2':withfd(lambda w,x:os.lseek(x,w(2),0)),'lseek3':withfd(lambda w,x:os.lseek(x,2,w(1))),'fstat':withfd(lambda w,x:os.fstat(w(x)).st_size),
'ftruncate':withfd(lambda w,x:os.ftruncate(w(x),11)),'ftruncate2':withfd(lambda w,x:os.ftruncate(x,w(11))),'dup':withfd(lambda w,x:os.close(os.dup(w(x)))),'dup2':withfd(lambda w,x:os.dup2(w(x),55)),
'isatty':withfd(lambda w,x:os.isatty(w(x))),'fsync':withfd(lambda w,x:os.fsync(w(x))),'fchmod':withfd(lambda w,x:os.fchmod(x,w(0o644))),'chmod':lambda w:os.chmod('f',w(0o644)),'access':lambda w:os.access('f',w(4)),
'openflags':lambda w:os.close(os.open('f',w(0))),'openmode':lambda w:os.close(os.open('f',0,w(0o600))),'mkdir':lambda w:(os.mkdir('q',w(0o755)),os.rmdir('q')),'umask':lambda w:os.umask(w(0o22)),'pread':withfd(lambda w,x:os.pread(x,w(3),w(1))),
'pwrite':withfd(lambda w,x:os.pwrite(x,b'h',w(0))),'get_inheritable':withfd(lambda w,x:os.get_inheritable(w(x))),'set_inheritable':withfd(lambda w,x:os.set_inheritable(x,w(0))),'get_blocking':withfd(lambda w,x:os.get_blocking(w(x))),
'set_blocking':withfd(lambda w,x:os.set_blocking(w(x),True)),'strerror':lambda w:os.strerror(w(2)),'WIFEXITED':lambda w:os.WIFEXITED(w(0)),'WEXITSTATUS':lambda w:os.WEXITSTATUS(w(256)),'WTERMSIG':lambda w:os.WTERMSIG(w(9)),'wstatus':lambda w:os.waitstatus_to_exitcode(w(256)),
'major':lambda w:os.major(w(256)),'_makedev':lambda w:os.makedev(w(1),w(2)),'_sysconf':lambda w:os.sysconf(w(30)),'fpathconf':withfd(lambda w,x:os.fpathconf(x,w(3))),'_confstr':lambda w:os.confstr(w(0)),'_urandom':lambda w:len(os.urandom(w(1))) if n_ok(w) else 'skip','pipe2':lambda w:[os.close(i) for i in os.pipe2(w(0))],
'getpgid':lambda w:os.getpgid(w(0))>0,'getsid':lambda w:os.getsid(w(0))>0,'getpriority':lambda w:os.getpriority(w(0),w(0)),'sched_getscheduler':lambda w:os.sched_getscheduler(w(0)),'_sched_getaffinity':lambda w:len(os.sched_getaffinity(w(0)))>0,'sched_prio':lambda w:os.sched_get_priority_max(w(1)),
'kill':lambda w:os.kill(os.getpid(),w(0)),'posix_fadvise':withfd(lambda w,x:os.posix_fadvise(x,w(0),w(1),w(0))),'posix_fallocate':withfd(lambda w,x:os.posix_fallocate(x,w(0),5)),'truncate':lambda w:os.truncate('f',w(11)),'lockf':withfd(lambda w,x:os.lockf(x,w(0),w(0))),'mkfifo':lambda w:(os.mkfifo('p',w(0o600)),os.unlink('p')),
'fcntl':withfd(lambda w,x:fcntl.fcntl(w(x),1)),'fcntl2':withfd(lambda w,x:fcntl.fcntl(x,w(1))),'fcntl3':withfd(lambda w,x:fcntl.fcntl(x,2,w(0))),'flock':withfd(lambda w,x:fcntl.flock(x,w(8))),'_eventfd':lambda w:os.close(os.eventfd(w(1),w(0))),'_memfd':lambda w:os.close(os.memfd_create('a',w(0))),'waitpid':lambda w:os.waitpid(-1,w(1)),
'chown':lambda w:os.chown('f',w(os.getuid()),-1),'chowng':lambda w:os.chown('f',-1,w(os.getgid())),'fchown':withfd(lambda w,x:os.fchown(x,w(os.getuid()),-1)),'_nice':lambda w:os.nice(w(0)) is not None,'sigraise':lambda w:signal.raise_signal(w(17)),'strsignal':lambda w:signal.strsignal(w(9)),'getsignal':lambda w:str(signal.getsignal(w(17))),'setitimer':lambda w:signal.getitimer(w(0)),'siginterrupt':lambda w:signal.siginterrupt(w(17),False),'_unshare':lambda w:os.unshare(w(0)),
'copy_file_range':withfd(lambda w,x:os.copy_file_range(x,x,w(0))),'sendfile':withfd(lambda w,x:os.sendfile(x,x,w(0),w(0))),'fdopen':withfd(lambda w,x:os.fdopen(w(x),closefd=False).name is not None),'fdatasync':withfd(lambda w,x:os.fdatasync(w(x))),'fchdir':lambda w:(lambda x:(os.fchdir(w(x)),os.close(x))[0])(os.open('.',0)),'_closerange':lambda w:os.closerange(w(900),w(901)),'_setns':withfd(lambda w,x:os.setns(x,w(0))),'device_encoding':lambda w:os.device_encoding(w(50)),'ttyname':withfd(lambda w,x:os.ttyname(w(x))),'minor':lambda w:os.minor(w(3)),'splice':withfd(lambda w,x:os.splice(x,x,w(1))),'_pidfd':lambda w:os.close(os.pidfd_open(os.getpid(),w(0))),'_utime':lambda w:os.utime('f',(w(1),w(1))),'_utimens':lambda w:os.utime('f',ns=(w(1),w(1))),'_getxattr':lambda w:os.setxattr('f','user.a',b'x',w(0)),'_getrandom':lambda w:len(os.getrandom(w(1))) if n_ok(w) else 'skip','ioctl':withfd(lambda w,x:fcntl.ioctl(x,w(0x5401),bytes(64))),
}
def n_ok(w):
    v=w(1)
    return not (isinstance(v,int) and v>1<<20)
SK={'kill':('bool',),'sigraise':('bool',),'siginterrupt':('bool',),'readn':('big31',),'close':(), 'ftruncate2':('big31',),'truncate':('big31',),'pread':('big31',),'pwrite':('big31',),'copy_file_range':(),'posix_fallocate':('big31',),'umask':(),'closerange':('big31','low31','wrap64'),'getrandom':('big31','wrap64'),'urandom':('big31','wrap64','index80')}
for k,f in F.items():
    if k[0] != '_': t(k,f)
os.close(0); os.open('/dev/null',os.O_RDWR)
os.dup2(STDOUT,1)
sys.stdout.write(OUT.getvalue())
os.chdir('/'); import shutil; shutil.rmtree(d)
