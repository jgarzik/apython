"""The native _decimal: what decimal.py hands out is it, and it answers,
refuses and words its refusals as CPython's does."""
import copy
import decimal
import fractions
import inspect
import math
import pickle
import _decimal

assert decimal.Decimal is _decimal.Decimal
for tp in (decimal.Decimal, decimal.Context):
    for n in sorted(vars(tp)):
        if n in ("__new__", "flags", "traps"):
            continue
        o = vars(tp)[n]
        try:
            sig = str(inspect.signature(o))
        except (TypeError, ValueError) as e:
            sig = type(e).__name__
        print(tp.__name__, n, type(o).__name__, sig, repr(getattr(o, "__doc__", None))[:60])
print([n for n in dir(_decimal) if n != "__file__"])
for n in ("getcontext", "setcontext", "localcontext"):
    f = getattr(_decimal, n)
    print(f, f.__module__, inspect.signature(f))


d=decimal.Decimal(1); c=decimal.Context()
def t(f):
    try: print(f())
    except Exception as e: print(type(e).__name__,e)
for n in ('exp','compare','quantize','fma','to_integral','is_nan','is_normal','copy_abs','__round__','__format__','as_tuple','from_float','__copy__','__reduce__','adjusted'):
    t(lambda: getattr(d,n)(1,2,3,4,5))
t(lambda: getattr(d,n)())
t(lambda: getattr(d,n)(bad=1))
t(lambda: getattr(decimal.Decimal,n)(3))
for n in ('exp','add','power','fma','Etiny','create_decimal','create_decimal_from_float','copy','is_canonical','clear_flags'):
    t(lambda: getattr(c,n)(1,2,3,4,5))
t(lambda: getattr(c,n)())
t(lambda: getattr(c,n)(bad=1))
t(lambda: decimal.Decimal(1,2,3))
t(lambda: decimal.Decimal(1,2))
t(lambda: decimal.Decimal(None))
t(lambda: decimal.Context(1,2,3,4,5,6,7,8,9))
t(lambda: decimal.Context(prec='x'))
t(lambda: decimal.Context(prec=0))
t(lambda: decimal.Context(Emin=1))
t(lambda: decimal.Context(Emax=-1))
t(lambda: decimal.Context(clamp=3))
t(lambda: decimal.Context(capitals=3))
t(lambda: decimal.Context(rounding=3))
t(lambda: decimal.Context(flags=3))
t(lambda: decimal.Context(flags={}))
t(lambda: decimal.Context(traps=[3]))
t(lambda: decimal.Context(prec=2**70))
t(lambda: decimal.setcontext(3))
t(lambda: decimal.localcontext(3))
t(lambda: decimal.localcontext(bad=3))
def dl(): del c.prec
t(dl)
def dl(): del c.flags[decimal.Inexact]
t(dl)
def dl(): c.xyz=3
t(dl)
t(lambda: c.flags[3])
t(lambda: c.flags.__class__()[3])
t(lambda: len(c.flags.__class__()))
t(lambda: c.flags==c.traps)
t(lambda: c.flags==c.flags.copy())
t(lambda: c.flags<c.traps)
t(lambda: hash(c.flags))
t(lambda: list(c.flags))
t(lambda:dict(c.traps))
t(lambda: decimal.Inexact in c.traps)
t(lambda:c.traps.get(3))
t(lambda: d<'x')
t(lambda: d<1j)
t(lambda: d==1+0j)
t(lambda: d==1j)
t(lambda: d+'x')
t(lambda: 'x'+d)
t(lambda: d+1.5)
t(lambda: d.__add__(1.5))
t(lambda: pow(10,decimal.Decimal(2),7))
t(lambda: pow(d,2.5,7))
t(lambda: d.__rdivmod__('x'))
t(lambda: d.__pow__(2,3))
t(lambda: d.__rpow__(2,3))
t(lambda: d.__rpow__(2))
t(lambda:d.__pow__('x'))
for s in ('(0,1)','(2,(1,),1)','(0,(1,2),"X")','(0,(10,),1)','(0,(1,),"F")','(1,(1,2),"n")','(0,(),0)','(0,(),"N")','[1,[1,2],3]','(0,(1,),2**70)','(2**70,(1,),1)','(0,(2**70,),1)','(0,3,1)','(0,(1,),1.5)','(True,(True,),False)'):
    t(lambda: decimal.Decimal(eval(s)))
for s in ('nan','-nan123','snan','inf','-inf','',' ','_','1__2','_1','\u0661\u0662','\u0661_\u0662','1\x002','\x001','\u20031\u2003','\ud800','1_','\x851','\t1\n'):
    t(lambda: decimal.Decimal(s))
t(lambda: c.create_decimal(s))
t(lambda: decimal.Decimal(s).as_tuple())
t(lambda: float(decimal.Decimal(s)))
t(lambda: int(decimal.Decimal(s)))
t(lambda: hash(decimal.Decimal(s))==hash(decimal.Decimal(s)))
t(lambda: decimal.Decimal(s).as_integer_ratio())
for f in (0.0,-0.0,5e-324,1.7976931348623157e308,float('nan'),-float('nan'),float('-inf'),2.0**60,0.1,-3.75,2**-30,1e22,1e23): t(lambda: decimal.Decimal(f))
t(lambda: c.create_decimal(f))
t(lambda: decimal.Decimal.from_float(f))
t(lambda: hash(decimal.Decimal(f))==hash(f))
t(lambda: float(decimal.Decimal(f))==f)
t(lambda: decimal.Decimal.from_float('x'))
t(lambda: decimal.Decimal.from_float(True))
t(lambda: c.create_decimal_from_float('1'))
for f in ('','.3f','010.2e','>20','*^20','\x00>10','n','_d','z.2f','%','+,.1f','xx','.0f','é>12.2f','e','G','.2'): t(lambda: format(decimal.Decimal('-1234.5678'),f))
t(lambda: round(decimal.Decimal('2.5')))
t(lambda: round(decimal.Decimal('2.55'),1))
t(lambda: round(d,1.5))
t(lambda: round(d,-2**63))
t(lambda: round(decimal.Decimal('1234'),-2))
t(lambda: int(decimal.Decimal('1e5000'))==10**5000)
t(lambda: int(decimal.Decimal('-12345678901234567890123456789.9')))
t(lambda: decimal.Decimal('1e-400').as_integer_ratio()==(1,10**400))
t(lambda: object.__new__(decimal.Decimal))
t(lambda: decimal.Decimal.__new__(int))
t(lambda: decimal.Decimal.__new__())
t(lambda: type(decimal.localcontext())())
t(lambda: c.canonical(3))
t(lambda: c.copy_decimal(3))
t(lambda: c.is_canonical(3))
t(lambda: c._apply(decimal.Decimal('1.'+'2'*50)))
t(lambda:c.power(a=2,b=3))
t(lambda: c.divmod(7,2))
t(lambda: c.number_class(3))
t(lambda: c.to_sci_string(3))
t(lambda: c.to_eng_string(decimal.Decimal('1e5')))
t(lambda: c.radix())
t(lambda: c.same_quantum(1,2))
t(lambda: c.Etop())


# Arithmetic, contexts and copies
Decimal = decimal.Decimal
localcontext = decimal.localcontext
getcontext = decimal.getcontext
InvalidOperation = decimal.InvalidOperation
ROUND_UP = decimal.ROUND_UP
a=Decimal('1.23'); b=Decimal(7)
print(a+b,a-b,a*b,a/b,a//b,a%b,divmod(a,b),a**2,pow(b,3,5),-a,+a,abs(-a),bool(a),int(a),float(a),hash(a),repr(a))
print(1+a,a+1,2-a,2*a,2/a,10//a,10%a,divmod(10,a),2**a)
print(getcontext(), getcontext().flags)
print(a<b,a==1.23,Decimal('1.5')==1.5,a!=b,a>=b, Decimal(1)==1)
print(format(Decimal('1234567.891'),',.2f'), f"{a:>10}", f"{a:.1%}")
with localcontext(prec=5) as c: print(Decimal(1)/3, c.prec)
print(a.as_tuple(), a.as_integer_ratio(), round(a,1), round(a), math.floor(a), math.ceil(a))
print(Decimal((1,(1,2,3),-2)), Decimal(1.1), Decimal(10**40), Decimal(' 1_000 '), int(Decimal('1e30')))
try: Decimal(1)/0
except ZeroDivisionError as e: print(type(e).__mro__, e)
try: Decimal('abc')
except InvalidOperation as e: print(type(e), e)
print(pickle.loads(pickle.dumps(a)), copy.deepcopy(a), pickle.loads(pickle.dumps(getcontext())))
Fraction = fractions.Fraction
print(Decimal('0.5')==Fraction(1,2), Decimal('0.5')<Fraction(2,3), hash(Decimal('0.5'))==hash(0.5), hash(Decimal(10**30))==hash(10**30), hash(Decimal('-2.5'))==hash(-2.5))
class D(Decimal): pass
d=D('3.3'); d.x=1; print(d,type(d),type(d+1),d.x, D(d))
print(a.quantize(Decimal('0.1'),rounding=ROUND_UP), a.sqrt(), a.fma(2,3), b.exp(), complex(a))
