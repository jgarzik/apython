# posix_spawn() and posix_spawnp(): what each argument may be.
import warnings, re, os, signal, collections
warnings.simplefilter('ignore')
NT=collections.namedtuple('NT','a b c')
T='/bin/true'
class I:
    def __init__(s,v): s.v=v
    def __index__(s): return s.v
class Boom:
    def __index__(s): raise KeyError('boom')
    def __bool__(s): raise KeyError('bool')
    def __iter__(s): raise KeyError('iter')
def go(tag,*a,**k):
    for f in os.posix_spawn, os.posix_spawnp:
        try:
            pid=f(*a,**k); r=('pid',os.waitstatus_to_exitcode(os.waitpid(pid,0)[1]))
        except BaseException as e: r=(type(e).__name__,str(e),getattr(e,'filename',None))
        print(tag, f.__name__, re.sub(r'0x[0-9a-f]+', 'X', repr(r)))
O=os.POSIX_SPAWN_OPEN;C=os.POSIX_SPAWN_CLOSE;D=os.POSIX_SPAWN_DUP2
go('plain',T,[T],{}); go('none',T,[T],None); go('noargs'); go('one',T); go('two',T,[T]); go('four',T,[T],{},1)
go('kwpath',path=T,argv=[T],env={})
go('badkw',T,[T],{},zork=1); go('badkw2',T,[T],{},zork=1,setsid=True)
go('argvstr',T,'x',{}); go('argvempty',T,[],{}); go('argv0',T,[''],{}); go('argvint',T,[1],{}); go('argvtuple',T,(T,),{}); go('argvgen',T,iter([T]),{}); go('argvnul',T,['a\0b'],{})
go('env',T,[T],[1]); go('envk',T,[T],{1:'a'}); go('enveq',T,[T],{'a=b':'c'}); go('envempty',T,[T],{'':'c'}); go('envint',T,[T],5); go('envv',T,[T],{'a':1}); go('envnul',T,[T],{'a':'b\0'})
go('path',5,[T],{}); go('pathnone',None,[T],{}); go('enoent','/nonexist',[T],{}); go('pathb',b'/bin/true',[T],{}); go('pathf',1.5,[T],{})
for i,fa in enumerate([None,[],(),5,'x',[1],[()],[[C,5]],[(9,)],[(C,)],[(C,1,2)],[(C,'x')],[(C,1.5)],[(C,2**31)],[(C,2**80)],[(C,-1)],[(C,99)],[NT(D,1,2)],[(D,1)],[(D,1,2,3)],[(D,1,'a')],
 [(D,2**40,1)],[(D,1,-5)],[(O,)],[(O,1,'/dev/null',0)],[(O,1,'/dev/null',os.O_WRONLY,0o600)],[(O,'a','/dev/null',0,0)],[(O,1,5,0,0)],[(O,1,None,0,0)],[(O,1,'/dev/null','a',0)],[(O,1,'/dev/null',0,'a')],[(O,1,'/dev/null',0,-1)],[(O,1,'/dev/null',0,2**70)],[(O,1,'/dev/null',2**40,0)],[(O,1,'/none/x',0,0)],[(O,-1,'/dev/null',0,0)],[(O,1,'a\0b',0,0)],[(O,1,b'/dev/null',1,0)],
 [('a',1)],[(None,)],[(1.5,1)],[(2**70,1)],[(I(C),1)],[(Boom(),1)],[(C,Boom())],Boom(),{},[(True,1)],[(O,1,1.5,0,Boom())]]):
    go('fa%d'%i,T,[T],{},file_actions=fa)
for v in None,0,-1,5**20,'a',1.5,I(0),Boom(),2**31,-2**31-1,True: go('pg %r'%(type(v),)+str(v)[:6],T,[T],{},setpgroup=v)
for v in None,0,1,'','a',Boom(),2**90: go('rst %s'%str(v)[:6],T,[T],{},resetids=v); go('sid %s'%str(v)[:6],T,[T],{},setsid=v)
for v in None,[],[1],[0],[65],[signal.SIGTERM],[9],['a'],5,Boom(),[2**70],[-1],{signal.SIGINT},[1.5],[33]: go('mask %s'%str(v)[:12],T,[T],{},setsigmask=v); go('def %s'%str(v)[:12],T,[T],{},setsigdef=v)
P=os.sched_param

for v in None,(),5,[0,P(0)],(None,P(0)),(0,P(0)),(os.SCHED_OTHER,P(0)),(0,0),(0,None),(0,P(0),1),('a',P(0)),(1.5,P(0)),(2**40,P(0)),(99,P(0)),(0,P(99)),(0,P('a')),(0,P(2**40)),(None,P(5)),(Boom(),P(0)),(0,P(None)),(None,1): go('sch %s'%str(v)[:22].replace(hex(0),''),T,[T],{},scheduler=v)
for a in (T,[T],{}),: print(os.posix_spawn.__doc__[:60], os.posix_spawn.__text_signature__)
go('several',T,[T],{},file_actions=5,setpgroup='a',setsigmask=5,scheduler=5)
go('several2',T,[T],{},setpgroup='a',resetids=Boom(),setsid=Boom(),setsigmask=5,scheduler=5)
go('several3',5.5,5,5,file_actions=5)
go('several4',T,5,5,file_actions=5)
