# Where `:=` may be written in comprehensions, annotations and type parameters,
# and which rule is reported, at which column, when it may not.
for s in """[x for a[b := c] in y]
[x for a[b := c] in y if b]
[x for a[b := c].d in y]
[x for a[b := c], b in y]
[x for a in y for q[b := c] in z]
[x for q[lambda: (b := c)] in z]
[x for q[[b := 1 for z in y]] in z]
def f(): [x for a[b := c] in y]
class C: [x for a[b := c] in y]
class C: [x for a in (b := c)]
[(b := 1) for a[b := c] in y]
[x for a in (b := 1)]
[x for a in (b := 1) if 1]
[x for a in y if [z for k in (b := 1)]]
[x for a in [z for k in (b := 1)]]
[x for a in (lambda: (b := 1))]
{(yield) for a in y if (x := 1) for (x,) in z}
{(yield) for a in y}
[(x := 1) for a in y for x in z]
[(a := 1) for a in y]
[1 for a in y for x in z if (x := 1)]
[1 for a in y if (x := 1) for x in z]
[1 for a in y if (x := 1) for x.b in z]
[1 for a in y if (a := 1)]
[[(a := 1) for q in w] for a in y]
[[(a := 1) for q in w if [(a := 2) for z in z]] for a in y]
[lambda: (a := 1) for a in y]
[(self := 1) for (self, b) in y]
type X = [1 for a in y if (b := 1)]
type X = [1 for a[b := 1] in y]
type X = (b := 1)
type X = [1 for a in (b := 1)]
class C[T: [1 for a in y if (b := 1)]]: pass
class C[T]([1 for a in y if (b := 1)]): pass
def f[T](x: [1 for a in y if (b := 1)]): pass
def f[T](x: (b := 1)): pass
def f(x: (b := 1)): pass
x: (b := 1)
x: (yield)
a[(yield)]: int
a[(yield)].b: int
a[*b]: int
a[*b, c]: int
a[*b, c]: int = 1
a[1:(yield)]: int
a[1:2, (yield)]: int
(yield).b: int
(yield)[0]: int
(a): (yield)
a[b := (yield)]: int
a[[(yield)]]: int
a[await b]: int
def f(): a[*b]: int
def f(): a[(yield)]: int; print(1)
def f(): a.b: (yield)
class C: a[*b]: int
a[*b:c]: int
a[b:c, *d]: int
a[(*b, c)]: int
a[[*b, c]]: int
del a[*b]
a[*b] += 1
a[*b]
[x for b in c if (x := 1)]
[c for x in b if (x := 1)]
[c for b in b if (x := (a for a._ in b if (x := 1)))]
[c for b in b if (x := (a := b for a._ in b))]
((a := b) for a._ in b)
(a := b for a._ in b)
[(a := b) for a._ in b]
[a := b for a._ in b]
[a := b for a in b]
[(a := b) for a[0] in b]
[1 for a._ in b if (a := 1)]
[1 for a._, c in b if (a := 1)]
(1 for (yield from {p := b, a}).match in c)
((yield) for x in c)
(1 for (yield).x in c)
(1 for b[(yield)] in c)
(1 for x in c for b[(yield)] in c)
[1 for (yield).x in c]
def f(): (1 for (yield).x in c)
def f(): (1 for (yield from {p := b, a}).match in c)
[_ for (yield).x in c]
[1 for a in b if (c := 1) for c.x in b]
[1 for a in b if (c := 1) for c[0] in b]
[1 for a in b if (c := 1) for (c, d.e) in b]
type X = [_ for a in type if (b := 1)]
type X = [_ async for (a,) in type if (b := 1)]
type X = {**p(c) @ -[_ for a in t if (b := 1)]}
[1 for a[:lambda p: q, [x]] in b if (x := 1)]
[1 for a[[x]] in b if (x := 1)]
[1 for a[:c, x] in b if (x := 1)]
[1 for a[lambda: 1][x] in b if (x := 1)]
[1 for a[x] in b if (x := (1 for z in b))]
[1 for a[x] in b if (x := (1 for z in b if (x := 2)))]
[1 for a[x] in b if (x := (1 for z in b if x))]
[1 for a[x] in b if (x := (1 for z._ in b))]
[1 for a[:lambda p: q, [x]] in b if (x := (1 for z in b))]
[1 for a[[q for q in x]] in b if (x := 1)]
[1 for a[[q for q in w]][x] in b if (x := 1)]
[1 for a[[q for q in w], x] in b if (x := 1)]
[1 for a[x, [q for q in w]] in b if (x := 1)]
[(x := 1) for a[lambda: x] in b]
[(x := 1) for a[lambda: x, x] in b]
[(x := 1) for a[(1 for q in w), x] in b]
[(x := 1) for a[(1 for q in w), [z for (z, x) in y]] in b]
type X = p(c)[[_ for (a,) in t if (b := 1)]]
type X = {**p(c) @ -[_ async for (a,) in type if (b := 1)], **(a := 1)}
type X = ([_ async for (a,) in type if c], (b := 1))
type X = ([_ for a[(b := 1)] in type if c], (b := 1))
type X = ([_ for a in [z for z[(b := 1)] in type]], (b := 1))
type X = [_ for a in type if [z for z in (b := 1)]]
type X = [_ for a in type if (lambda: (b := 1))]
{**(yield), (await x): c}
{**[(a:=1) for a in b], [(c := 1) for c in d]: 1}
{1: [(c := 1) for c in d], **[(a:=1) for a in b]}
{**[(a:=1) for a in b], 2: [(c := 1) for c in d]}
{[(e:=1) for e in b]: 2, **[(c := 1) for c in d]}""".splitlines():
    try:
        compile(s, "f", "exec")
        print("ok", s)
    except SyntaxError as e:
        print(e.msg, e.lineno, e.offset, e.end_offset, s)
