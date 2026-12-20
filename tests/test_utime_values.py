# os.utime() takes whole seconds exactly and divides nanoseconds with divmod().
import tempfile,os,fractions,decimal
d,f=tempfile.mkstemp(); os.close(d)
class I:
    def __init__(s,v): s.v=v
    def __index__(s): return s.v
class Fl(float): pass
class In(int): pass
class D:
    def __init__(s,r): s.r=r
    def __divmod__(s,o): return s.r
class T(tuple): pass
def t(n,**k):
    os.utime(f,(5,5))
    try: os.utime(f,**k); s=os.stat(f); r=(s.st_atime_ns,s.st_mtime_ns)
    except BaseException as e: r=type(e).__name__+': '+str(e)
    print(n,r)
for v in 0,1,-1,1.5,-1.5,-0.25,-1e-9,1e-10,-1e-10,0.999999999,0.9999999999,1234567890.123456789,-1234567890.987654321,2**53+1 if 0 else 2**33+1,2**63,2**64,-2**63-1,1e19,1e300,float('inf'),float('nan'),I(7),Fl(1.5),In(3),True,None,'a',decimal.Decimal('1.5'),fractions.Fraction(3,2),[1]:
    t('sec %s'%type(v).__name__+' '+(repr(v) if 'object' not in repr(v) else ''),times=(v,1)); (abs(v)<2**63+1 if type(v) is int else True) and t('ns '+(repr(v) if 'object' not in repr(v) else ''),ns=(v,1))
for r in (1,2),(1,),5,[1,2],(1,2.5),('a',1),(2**64,1),(1,2**64),(1.5,1): t('divmod %r'%(r,),ns=(D(r),1))
for x in (),(1,),(1,2,3),[1,2],5,T((1,2)),None: t('times %r'%(x,),times=x) if x is not None else None; t('ns %r'%(x,),ns=x)
t('both',times=(1,2),ns=(1,2)); t('bothnone',times=None,ns=(1,2))
os.unlink(f)
