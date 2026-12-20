# The signal sets of pthread_sigmask() and the like, and the two glibc keeps.
import signal,warnings
warnings.simplefilter('always')
def show(*a,**k): print('warn',a[1].__name__,a[0])
warnings.showwarning=show
def t(f,*a):
    try: r=f(*a); print(f.__name__,a,r)
    except BaseException as e: print(f.__name__,a,type(e).__name__,e)
for v in [32],[33],[0],[65],[-5],[2**70],[-2**70],[2**63],range(1,65),[1.5],['a'],5,None,[True],[10,99]:
    t(signal.pthread_sigmask,signal.SIG_BLOCK,v); t(signal.sigtimedwait,v,0); signal.pthread_sigmask(signal.SIG_SETMASK,[])
warnings.simplefilter('error'); t(signal.pthread_sigmask,signal.SIG_BLOCK,[32])
