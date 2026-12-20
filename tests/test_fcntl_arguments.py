# fcntl, ioctl, flock and lockf: buffers of every kind, integers, descriptors.
import re,tempfile,warnings,fcntl,termios,os,pty,array,mmap,struct,socket,sys
m,s=pty.openpty()
fcntl.ioctl(m,termios.TIOCSWINSZ,struct.pack('HHHH',24,80,0,0))
G=termios.TIOCGWINSZ
class I:
    def __init__(s,v): s.v=v
    def __index__(s): return s.v
class Boom:
    def __index__(s): raise KeyError('boom')
class F:
    def __init__(s,v): s.v=v
    def fileno(s): return s.v
def t(n,f,show=None):
    try: r=repr(f())[:160]
    except BaseException as e: r=type(e).__name__+': '+str(e)
    print(n,re.sub(r'0x[0-9a-f]+','X',r), '' if show is None else (bytes(show)[:12],len(show)))
for mut in (),(True,),(False,),(0,),(1.5,):
    for n,mk in dict(bytes8=lambda:bytes(8),bytearray8=lambda:bytearray(8),array=lambda:array.array('H',[0]*4),mv=lambda:memoryview(bytearray(8)),mvro=lambda:memoryview(bytes(8)),mvh=lambda:memoryview(array.array('H',[0]*4)),mm=lambda:mmap.mmap(-1,4096),str8=lambda:'\0'*8,ba300=lambda:bytearray(300),ba1024=lambda:bytearray(1024),ba1025=lambda:bytearray(1025),b300=lambda:bytes(300),b1024=lambda:bytes(1024),b1025=lambda:bytes(1025),ba5000=lambda:bytearray(5000),mvstep=lambda:memoryview(bytearray(16))[::2],non=lambda:None,fl=lambda:1.5,lst=lambda:[0],u=lambda:'é'*4).items():
        a=mk(); t(f'ioctl {n} {mut}',lambda:fcntl.ioctl(m,G,a,*mut), a if isinstance(a,(bytearray,)) else a.tobytes() if hasattr(a,'tobytes') else a[:8] if isinstance(a,mmap.mmap) else None)
for n,v in dict(i=0,big=2**31,neg=-1,low=-2**31-1,w=2**64,idx=I(0),boom=Boom(),t=True).items():
    t('ioarg '+n,lambda:fcntl.ioctl(m,termios.TIOCSBRK,v)); t('iocode '+n,lambda:fcntl.ioctl(m,v,bytes(64))); t('iofd '+n,lambda:fcntl.ioctl(v if n!='i' and n!='t' else 99,G,bytes(8)))
    t('fcarg '+n,lambda:fcntl.fcntl(m,fcntl.F_SETFD,v)); t('fccmd '+n,lambda:fcntl.fcntl(m,v if n not in 'i t idx' else 77,0)); t('flop '+n,lambda:fcntl.flock(m,v))
t('ioG64',lambda:fcntl.ioctl(m,G+2**32,bytes(8))); t('ioGneg',lambda:fcntl.ioctl(m,G-2**32,bytes(8))); t('ioGidx',lambda:fcntl.ioctl(m,I(G),bytes(8))); t('ioGf',lambda:fcntl.ioctl(m,1.5,bytes(8)))
for n,v in dict(b=bytes(32),b300=bytes(300),b1024=bytes(1024),b1025=bytes(1025),ba=bytearray(32),arr=array.array('b',bytes(32)),mv=memoryview(bytes(32)),st='\0'*32,u='é'*16,non=None,fl=1.5,l=[]).items(): t('fcbuf '+n,lambda:fcntl.fcntl(1,fcntl.F_GETLK,v))
for fd in F(m),F(-1),F('a'),F(2**40),F(I(m)),F(Boom()),-1,I(m),None,'a',True,F(True): t('fd %s'%(type(fd).__name__),lambda:fcntl.ioctl(fd,G,bytes(8)))
for a in ((),(1,),(1,2,3,4,5)): t('argc ioctl %d'%len(a),lambda:fcntl.ioctl(*a)); t('argc fcntl %d'%len(a),lambda:fcntl.fcntl(*a)); t('argc flock %d'%len(a),lambda:fcntl.flock(*a)); t('argc lockf %d'%len(a),lambda:fcntl.lockf(*a))
t('kw',lambda:fcntl.ioctl(fd=m,request=G,arg=bytes(8))); t('kw2',lambda:fcntl.ioctl(m,G,bytes(8),mutate_flag=True)); t('kw3',lambda:fcntl.lockf(1,fcntl.LOCK_UN,len=1)); t('kw4',lambda:fcntl.fcntl(1,1,arg=0))
f=tempfile.NamedTemporaryFile('w+',delete=False)
for a in ((fcntl.LOCK_EX,),(fcntl.LOCK_SH,),(fcntl.LOCK_UN,),(0,),(99,),('a',),(2,'a'),(2,1.5),(2,None),(2,0,'a'),(2,0,0,'a'),(2,0,0,9),(2,1,1,1),(2,2**70),(2,0,2**70),(2,I(1),I(1),I(0)),(2**31,),(I(8),),(3,),(4,),(6,)): t('lockf %s'%re.sub('0x.*','',str(a))[:20],lambda:fcntl.lockf(f,*a)); t('flock %s'%re.sub('0x.*','',str(a))[:20],lambda:fcntl.flock(f,a[0]))
os.unlink(f.name)
ev=[]; on=[True]
sys.addaudithook(lambda e,a: on[0] and e.startswith('fcntl') and ev.append((e,a)))
t('aud',lambda:fcntl.ioctl(m,G,bytes(8))); t('aud',lambda:fcntl.fcntl(m,1)); t('aud',lambda:fcntl.fcntl(m,I(1),I(2))); t('aud',lambda:fcntl.flock(f,8)); t('aud',lambda:fcntl.lockf(f,8,1,2,0)); t('aud',lambda:fcntl.ioctl(m,termios.FIOCLEX,I(0))); on[0]=False
print([(e,[x if isinstance(x,(int,bytes,type(None))) else type(x).__name__ for x in a][1:]) for e,a in ev])
