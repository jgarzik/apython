# A store or delete the object refuses: the message depends on what the type
# has under the name, and is the same from a statement and from setattr.
class S(str): __slots__=()
class T:
    __slots__=('a',); c=1
    def m(self): pass
class P:
    @property
    def p(self): return 1
for o in ([],5,1j,5.0,'a',S(),T(),P(),None,(),{},print,[].append,iter([]),object()):
    for n in ('x','append','real','c','m','p','__class__','__dict__'):
        def st(): exec('o.%s=1'%n,{'o':o})
        def de(): exec('del o.%s'%n,{'o':o})
        for f in (st,de,lambda:setattr(o,n,1),lambda:delattr(o,n)):
            try: f(); print('ok')
            except Exception as e: print(type(o).__name__,n,type(e).__name__,e)
