"""The native itertools: construction, refusals, pickled state and re-entry."""
import itertools as I, sys, warnings, operator, copy, gc, weakref
warnings.simplefilter('ignore')
class It:
    def __init__(s, n, exc=None): s.n = n; s.i = 0; s.e = exc
    def __iter__(s): return s
    def __next__(s):
        s.i += 1
        if s.i > s.n:
            if s.e: raise s.e
            raise StopIteration(5)
        return s.i
def t(f):
    try:
        r = f()
        print(r if not hasattr(r, '__next__') else ('it', type(r).__name__, [x if not hasattr(x, '__next__') and not (isinstance(x, tuple) and len(x) == 2 and hasattr(x[1], '__next__')) else 'iter' for x in I.islice(r, 40)]))
    except BaseException as e:
        print(type(e).__name__, e)
types = [n for n in sorted(dir(I)) if isinstance(getattr(I, n), type) and n != '__loader__']
argsets = [(), (1,), ([1, 2],), ([1, 2], 2), ([1, 2], -1), ([3, 1, 2], 3), ([1, 2, 3], 2, 3), ([1, 2, 3], 1, 3, 2), ([1, 2], 2, 3, 4, 5), (None, ['', 'a', (), 'b']), (bool, ['', 'a', (), 'b']), (len, ['', 'a', (), 'b']), (pow, [(2, 3), (3, 2)]), ([1, 2], [1, 0]), ('ab', 'xyz'), (1.5,), (2, 0.5), (2, -1), (True,), (True, True), (sys.maxsize,), (sys.maxsize - 1, 1), ('a',), (None, None), ([1, 2], 1.5), ([1, 2], 2**70), ([1, 2], 'x'), (5, [1]), (It(3), 2), (3, It(2)), ([], []), ([], 0), ([1], 0), (1j,), (It(3, ValueError('q')),)]
kws = [{}, {'r': 2}, {'n': 2}, {'repeat': 2}, {'times': 3}, {'step': 2}, {'initial': 9}, {'fillvalue': 0}, {'key': None}, {'zz': 1}, {'repeat': 0}, {'repeat': -1}, {'repeat': 2**62}, {'repeat': 1, 'zz': 1}, {'fillvalue': 1, 'z': 2}, {'func': pow}]
for n in types:
    T = getattr(I, n)
    for a in argsets:
        for kw in kws:
            aa = tuple(It(x.n, x.e) if isinstance(x, It) else x for x in a)
            if kw and len(a) > 2: continue
            print(n, a if not any(isinstance(x, It) for x in a) else 'It', kw, end=' ')
            t(lambda: T(*aa, **kw))
for n in types:
    T = getattr(I, n)
    if n in ('_grouper', '_tee', '_tee_dataobject'):
        t(lambda: type('S', (T,), {})); continue
    class S(T):
        def __init__(s, *a, **k): s.k = k
    class P(T): pass
    class Sl(T): __slots__ = ('__dict__', '__weakref__')
    for a in argsets[:16]:
        for X in (S, P, Sl):
            print(n, X.__name__, a, end=' ')
            try: x = X(*a, zz=1)
            except Exception as e: print(type(e).__name__, e)
            else: print(x.k, type(x).__name__)
    a = {'count': (), 'repeat': (1, 2), 'chain': ([1, 2], [3]), 'combinations': ([1, 2, 3], 2), 'combinations_with_replacement': ([1, 2], 2), 'product': ([1, 2], [3, 4])}.get(n)
    if a is not None:
        x = Sl(*a); x.foo = 1; w = weakref.ref(x); print(x.foo, x.__dict__, w() is x, next(x)); del x; print(w())
mk = dict(accumulate=[lambda: I.accumulate([1, 2, 3]), lambda: I.accumulate([1, 2, 3], pow, initial=4), lambda: I.accumulate([None, None], lambda a, b: None)],
 chain=[lambda: I.chain([1, 2], [3]), lambda: I.chain.from_iterable([[1], [2, 3]]), lambda: I.chain(), lambda: I.chain([1], 5, [2])],
 combinations=[lambda: I.combinations('abcd', 2), lambda: I.combinations('ab', 3), lambda: I.combinations('abc', 0)],
 cwr=[lambda: I.combinations_with_replacement('abc', 2), lambda: I.combinations_with_replacement('', 2), lambda: I.combinations_with_replacement('', 0)],
 permutations=[lambda: I.permutations('abcd'), lambda: I.permutations('abcd', 2), lambda: I.permutations('ab', 3), lambda: I.permutations('', 0), lambda: I.permutations('abc', 0)],
 product=[lambda: I.product('ab', 'xyz'), lambda: I.product('ab', ''), lambda: I.product(), lambda: I.product('ab', repeat=3)],
 compress=[lambda: I.compress('abc', [1, 0, 1])], count=[lambda: I.count(3), lambda: I.count(1.5, 2), lambda: I.count(sys.maxsize - 20), lambda: I.count(-3, -1), lambda: I.count(2**70), lambda: I.count(True)],
 cycle=[lambda: I.cycle([1, 2, 3]), lambda: I.cycle([])], dropwhile=[lambda: I.dropwhile(lambda x: x < 2, [1, 2, 1])], takewhile=[lambda: I.takewhile(lambda x: x < 2, [1, 2, 1])],
 filterfalse=[lambda: I.filterfalse(None, [0, 1, 0])], islice=[lambda: I.islice([1, 2, 3, 4, 5], 1, 4, 2), lambda: I.islice([1, 2, 3], None), lambda: I.islice(iter([1, 2, 3, 4]), 5, 6)], repeat=[lambda: I.repeat(1, 3), lambda: I.repeat(2)],
 starmap=[lambda: I.starmap(pow, [(1, 2), [2, 3]])], batched=[lambda: I.batched('abcde', 2), lambda: I.batched('abc', 5000), lambda: I.batched(range(5001), 4998)], pairwise=[lambda: I.pairwise('abcd'), lambda: I.pairwise('a')],
 zip_longest=[lambda: I.zip_longest('abc', 'x', [], fillvalue=0), lambda: I.zip_longest()], groupby=[lambda: I.groupby('aabc'), lambda: I.groupby([1, 2, 11], lambda x: x % 10)], tee=[lambda: I.tee(range(70))[0]])
def show(x, d=0):
    if d > 5: return '...'
    if isinstance(x, tuple): return '(' + ','.join(show(y, d + 1) for y in x) + ')'
    if isinstance(x, list): return '[' + ','.join(show(y, d + 1) for y in x) + ']'
    if type(x).__module__ == 'itertools' or type(x).__name__.endswith('iterator'):
        try: return type(x).__name__ + show(x.__reduce__(), d + 1)
        except Exception as e: return type(x).__name__ + repr(e)
    return repr(x) if not callable(x) else getattr(x, '__name__', '?')
def advance(f, i):
    x = f()
    try:
        for _ in range(i): next(x)
    except (StopIteration, TypeError): pass
    return x
for k, fs in mk.items():
    for f in fs:
        for i in (range(8) if k != 'tee' else [0, 1, 56, 57, 58, 70, 71]):
            x = advance(f, i)
            print(k, i, show(x) if k != 'batched' else '', end=' | ')
            if k != 'groupby':
                try: y = list(I.islice(copy.copy(x), 5)); print(show(y) if k != 'batched' else len(y), end=' | ')
                except Exception as e: print('E', type(e).__name__, e, end=' | ')
            x = advance(f, i)
            try: r = next(x); print(show(r) if k != 'batched' else len(r))
            except StopIteration as e: print('stop', e.value)
            except Exception as e: print(type(e).__name__, e)
L1 = lambda: iter([1])
st = [None, 5, (), (1,), (1, 2), ([1], 1), ([1, 2], 0), (L1(),), (L1(), L1()), (L1(), 3), (1, 2, 3), ((1, 0), (1, 2)), ((5, -5), (9, -9)), ((1, 0, 2, 3), (2, 1, 1, 1)), (0, 1), (9, 9), (-1, -1), ('a', 'b'), (2**70, 1), ([1], 2**40), [0, 1], 1.5, -3, 3, ((1, 2), 3), (3, (1, 2))]
for k, fs in mk.items():
    f = fs[0]
    for j, s in enumerate(st):
        x = f()
        if not hasattr(x, '__setstate__'): print(k, 'none'); break
        try: r = x.__setstate__(s)
        except Exception as e: print(k, j, type(e).__name__, e); continue
        try: print(k, j, r, show(list(I.islice(x, 9))) if k != 'groupby' else [(a, list(b)) for a, b in x])
        except Exception as e: print(k, j, type(e).__name__, e)
for a in [(), (5,), ([1],), ([1], 3), ([1], 0), ([1], -1), ([1], 1.5), ([1], 2**70), ([1], 2, 3), (5, 0)]:
    t(lambda: [list(x) for x in I.tee(*a)])
t(lambda: I.tee([1], n=2)); t(lambda: I.tee(iterable=[1]))
D = I._tee_dataobject
for a in [(L1(), [], None), (L1(), [1], None), (L1(), [1], 5), (L1(), [0] * 57, None), (L1(), [0] * 57, 5), (L1(), [0] * 58, None), (L1(), (), None), (5, [], None)]:
    t(lambda: show(D(*a)))
t(lambda: show(D(L1(), [0] * 57, D(L1(), [3], None))))
# groupby and its groups
g = I.groupby('aabbc'); k, a = next(g); print(k, next(a)); k2, b = next(g); print(k2, list(a), next(b), show(b), show(a)); print([(k, list(v)) for k, v in g], list(b))
g = I.groupby([1, 1, 2], lambda x: 1 // (2 - x)); k, a = next(g); t(lambda: list(a)); t(lambda: next(g))
# re-entry, and a StopIteration from a callback
class R:
    def __iter__(s): return s
    def __next__(s): return next(s.t)
r = R(); r.t, u = I.tee(r); t(lambda: next(u))
def stop(*a): raise StopIteration(7)
for x in (I.takewhile(stop, [1]), I.dropwhile(stop, [1]), I.filterfalse(stop, [1]), I.starmap(stop, [()]), I.accumulate([1, 2], stop), I.groupby([1], stop)):
    print(type(x).__name__, list(x))
for x in (I.islice(It(3), 1, None), I.pairwise(It(3)), I.batched(It(3), 2), I.zip_longest(It(2), It(1)), I.compress(It(3), It(2)), I.chain(It(1), It(2)), I.cycle(It(2))):
    print(type(x).__name__, list(I.islice(x, 9)))
err = ZeroDivisionError('z')
for x in (I.islice(It(3, err), 1, None), I.pairwise(It(3, err)), I.batched(It(3, err), 2), I.zip_longest(It(2, err), It(1)), I.compress(It(3, err), It(2)), I.chain(It(1, err), It(2)), I.cycle(It(2, err)), I.accumulate(It(2, err))):
    out = []
    for _ in range(6):
        try: out.append(next(x))
        except Exception as e: out.append(type(e).__name__)
    print(type(x).__name__, out)
class N:
    def __index__(s): return 2
class F:
    def __float__(s): return 2.0
    def __add__(s, o): return 'added'
t(lambda: I.count(N())); t(lambda: type(next(I.count(F())))); c = I.count(F(), 3); next(c); print(next(c) if 0 else 'ok')
t(lambda: I.combinations('abc', N())); t(lambda: I.permutations('abc', N())); t(lambda: I.repeat(1, N())); t(lambda: I.islice('abcd', N()))
class i2(int): pass
print(I.count(i2(3)), I.count(3, i2(1)), type(next(I.count(i2(3)))), I.count(0, True), I.count(1, 0), I.count(3, 2.0), I.count(step=-1), I.repeat('a', times=-5))
for x in (I.repeat(1), I.repeat(1, 4), I.count()): t(lambda: operator.length_hint(x, 3))
for C in ('combinations', 'product', 'permutations', 'combinations_with_replacement', 'accumulate'):
    try: getattr(I, C).foo = 1
    except Exception as e: print(type(e).__name__, e)
    try: del getattr(I, C).__next__
    except Exception as e: print(type(e).__name__, e)
t(lambda: I.count.__next__(5)); t(lambda: I.chain.__reduce__()); t(lambda: I.chain.__reduce__(5)); t(lambda: I.chain().__reduce__(5)); t(lambda: I.chain().__setstate__()); t(lambda: I.chain[int]); t(lambda: I.chain.from_iterable()); t(lambda: I.chain.from_iterable(5)); t(lambda: I.count()[0]); t(lambda: I.chain.__new__(int)); t(lambda: I.chain.__new__()); t(lambda: I.product.__new__(I.chain))
