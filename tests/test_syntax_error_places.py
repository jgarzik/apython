"""What a SyntaxError says and where it points, against CPython's own.

Every expression form is tried in every place one can stand, then sources with
one mistake each.  An error can come from the grammar, from the symbol table or
from code generation; which comes first when there are several, and whether the
exception's args hold the place or only its attributes do, depends on that.
"""
import warnings

warnings.simplefilter("ignore")

EXPRESSIONS = [
    'yield', 'yield 1', 'not a', 'lambda: 1', '*a', '**a', 'a := 1', '*a, b',
    'a, b', 'a if b else c', 'await a', 'a for a in b', '...', '(yield)',
    '*a or b', '*a | b', 'not a == b', '~not a', 'x=1', '',
]

CONTEXTS = [
    '%s', 'x = %s', 'x += %s', 'x: %s', 'x: int = %s', 'x: int = 1, %s',
    'x = y = %s', '(%s)', '(%s,)', '(a, %s)', '[%s]', '[a, %s]', '{%s}',
    '{a, %s}', '{a: %s}', '{%s: a}', '{**a, %s}', 'f(%s)', 'f(a, %s)',
    'f(k=%s)', 'f(*%s)', 'f(**%s)', 'x[%s]', 'x[a, %s]', 'x[%s:]', 'x[:%s]',
    'x[::%s]', 'x[a:b, %s]', 'return %s', 'return a, %s', 'raise %s',
    'raise a from %s', 'assert %s', 'assert a, %s', 'del %s', 'del a, %s',
    'if %s: pass', 'if a:\n pass\nelif %s: pass', 'while %s: pass',
    'for x in %s: pass', 'for x in a, %s: pass', 'for %s in a: pass',
    'for a, %s in a: pass', 'with %s: pass', 'with %s as x: pass',
    'with (%s): pass', 'with (%s as x): pass', 'with (a, %s): pass',
    'with a as %s: pass', '@%s\ndef f(): pass', 'def f(a=%s): pass',
    'def f(a: %s): pass', 'def f(*a: %s): pass', 'def f() -> %s: pass',
    'class C(%s): pass', 'lambda: %s', 'lambda a=%s: 1', 'a + %s', 'a == %s',
    'a and %s', 'a or %s', 'not %s', '-%s', 'a ** %s', 'a if %s else b',
    '%s if a else b', 'a if b else %s', '[x for x in %s]',
    '[x for x in a if %s]', '[%s for x in a]', '{%s for x in a}',
    '{%s: 1 for x in a}', '{1: %s for x in a}', '(%s for x in a)',
    '[x for %s in a]', "f'{%s}'", "f'{%s!r}'", "f'{a:{%s}}'",
    'match %s:\n case 1: pass', 'match a:\n case b if %s: pass',
    'match a, %s:\n case 1: pass', 'try: pass\nexcept %s: pass',
    'try: pass\nexcept* %s: pass', 'await %s', '(a := %s)', 'global %s',
    'import %s', 'from a import %s', 'type X = %s', 'type X[T: %s] = 1',
    'def f[T: %s](): pass', '%s = 1', '%s += 1', '%s: int', '%s: int = 1',
    'yield %s', 'yield a, %s', '(yield %s)', 'x = yield %s',
    '%s.a', '%s(1)', '%s[1]', 'a.%s', 'class C(a=%s): pass',
    'async def f():\n async for x in %s: pass',
    'async def f():\n async with %s: pass', 'a, %s = 1', '[a, %s] = 1',
    '%s; a', '%s + a', '%s, a', 'a = b, %s', 'print %s', 'exec %s',
]

SOURCES = [
    'if a:\n yield 1\nelse:\n yield 2\n', 'yield 1\nyield 2',
    'return (yield 1)', 'return await x', 'def f(): * a = b',
    'a: (yield) = (yield 2)', 'x = (yield 1) + (yield 2)',
    'while (yield 1): yield 2', 'for a in (yield 1): yield 2',
    'class A: return (yield)', 'def f():\n class B:\n  yield 1\n  yield 2',
    'try:\n yield 1\nexcept: yield 2\nfinally: yield 3',
    'with (yield 1): yield 2', '[(yield 1) for x in (yield 2)]',
    'async def f(): yield from x', 'async def f():\n return 1\n yield 2',
    'break\nyield 1', 'yield 1\nbreak', 'def f(a,a): pass\nyield 1',
    'yield 1\ndef f(a,a): pass', 'await x\nyield 1',
    'lambda: (await x)\nreturn', 'return (yield [(yield) for x in y])',
    '@(yield 1)\ndef f(): pass\nyield 2',
    'yield 1 if (yield 2) else (yield 3)', 'f(*(yield 1), x=(yield 2))',
    'continue\nreturn', 'def f(x=(yield 1)): return (yield)\nreturn',
    'return f(await x)', 'async with a: pass', 'async for a in b: pass',
    '[x async for x in y]', 'x = [await z for z in y]', 'def f(): await x',
    'def f(): return [await z async for z in y]', '*a = 1', '*a, *b = 1',
    '*a', 'print(*a) = 1', 'del *a', 'del (*a,b)', 'x = *a',
    'for *a in b: pass', 'global x; x: int',
    'yield\nfrom __future__ import division',
    'def f():\n global a\n nonlocal a', 'x=1\nglobal x', 'del (a,*b)',
    'del (a,*b,c)', 'del [*a]', 'del [a, *b]', 'del (a,b+1)', '(*a, b+1) = 1',
    'del (f(),)', '[*a,b]+=1', 'del a, *b', 'del (a,(*b,))',
    'a if 1 else b = 1', 'a, b += 1, 2', 'for a, b\n', 'f(a b)',
    'x = (1,\ny = 2\n', 'def f(a,*b=3,c): pass', 'if x\n pass', 'print 1',
    "f'{a!x}'", "f'{a b}'", 'x = [1,2\n', "'abc",
    'class C(a for b in c): pass', '{1:2, 3}', 'a.b: int, c',
    'import a from b', 'try:\n pass\nx',
    '[inf, cmd, kind, outf async  = item', "x = [\n'a'\n async \n",
    '{a async\n', '{**a async\n', 'f(a async\n', 'from  import x',
    'from . import x', 'from .. import (x)', 'raise a := b', '(a) := 1',
    '((a) := 1)', 'x[(a := 1):2]', '{(a := 1): 2}', '{a: (b := 1)}',
    'def f():\n try: pass\n except* E:\n  return 1',
    'def f():\n try: pass\n except* E:\n  return x',
    'for x in y:\n try: pass\n except* E:\n  break',
    'try:\n pass\nexcept E as f(): pass', 'with open(x) as 1: pass', 'a <> b',
    'a != b',
    'if a = 1: pass',
    'if a.b = 1: pass', 'f(a for b in c, d)', 'f(**a, *b)', 'f(a=1, b)',
    'f(**a, b)', 'f(a.b=1)', 'f(True=1)', 'match a:\n case 1+1: pass',
    'match a:\n case 1j+1: pass', 'match a:\n case -a: pass',
    'match a:\n case a.b as c.d: pass', 'match a:\n case A(b=1, 2): pass',
    "b'é'", "'a' b'b'", "f'{a:{b:{c:{d}}}}'", "f'{'", "f'{a'", "f'}'",
    "f'{!r}'", "f'{a!}'", "f'{a! r}'", "f'{*a}'", "f'{lambda x: 1}'",
    "f'{a = }'", '1a', '0777', '0b12', '0xg', '1__0', '1.e', "'''abc", '(',
    '[(', '(]', '{)', 'a)', '\\ a', 'a\\', '$', 'a ? b', '’a’', '\xa0a',
    'if a:\nb', 'if a:\n  b\n c', '  a', 'a\n  b', 'if a:\n\tb\n        c',
    'def f():\n', 'class A:\n\n\nx', 'while 1:\n', 'for a in b:\nc',
    'try:\na', 'try:\n a\nb', 'try:\n a\nexcept:\nb',
    'try:\n a\nexcept A, B: pass', 'try:\n a\nexcept:\n b\nexcept A:\n c',
    'try:\n a\nexcept A:\n b\nexcept* B:\n c', 'def f(a, *): pass',
    'def f(*, **k): pass', 'def f(a=1, b): pass', 'def f(a, /, b, /): pass',
    'def f(*a, /): pass', 'def f(**k, a): pass', 'def f(**k=1): pass',
    'def f((a, b)): pass', 'def f(a.b): pass', 'lambda *: 1',
    'lambda a=1, b: 1', 'lambda (a): 1', 'import a.b as c.d',
    'import a as b.c', 'from a import b,', 'from a import (b,,c)',
    'from a import *, b', 'global a, 1', 'nonlocal a.b', 'pass a',
    'return = 1', 'class = 1', 'None = 1', 'x.None = 1', 'True += 1',
    '__debug__ = 1', 'def __debug__(): pass', 'f() = 1', 'f() += 1',
    '(a, f()) = 1', 'a + 1 = 2', 'a = b + 1 = 2', '[x for x in y] = 1',
    '-a = 1', "'a' = 1", "f'a' = 1", '... = 1', 'a < b = 1', 'lambda: 1 = 1',
    '(yield) = 1', 'a if b else c = 1', '{1, 2: 3}', '{1: 2, 3}', '{1: }',
    '{1:2, **a, 3:}', '{**a for a in b}', '[*a for a in b]', '{1: *a}',
    '(a, b for c in d)', '[a, b for c in d]', '[a b]', '(a b)', '{a b}',
    '[a, b c, d]', 'x = 1 2', 'print a', 'print a, b', 'exec a', 'print',
    'a b', 'a 1', "'a' b", 'else: pass', 'elif a: pass',
    'if a: pass\nelse if b: pass', 'if a pass', 'while a pass', 'for a b',
    'for a in b pass', 'class A pass', 'def f() pass', 'with a pass',
    'match a\n case 1: pass', 'type X[T: int, *Ts: int] = 1',
    'type X[**P: (a, b)] = 1', 'type X[*Ts: (a, b)] = 1', 'type X = ',
    'def f[](): pass', 'async pass', 'async def f(): await', 'await = 1',
    'async x = 1', '@\ndef f(): pass', '@a\nb', 'a; ; b', 'a = ', 'a +',
    'a. b.', 'a..b', 'a.1', 'a[', 'a[]', 'not', 'a and', 'a is is b',
    'a not b', '-', '~',
]


def report(source, mode="exec"):
    try:
        compile(source, "<source>", mode)
    except SyntaxError as e:
        where = e.lineno, e.offset, e.end_lineno, e.end_offset, e.text
        print(ascii(source), mode, type(e).__name__, ascii(e.args), ascii(where),
              ascii(str(e)))
    else:
        print(ascii(source), mode, "compiles")


for context in CONTEXTS:
    for expression in EXPRESSIONS:
        source = context % expression
        report(source)
        if "\n" not in source:
            report(source, "eval")
        report("async def g():\n " + source.replace("\n", "\n "))
for source in SOURCES:
    for mode in "exec", "eval", "single":
        report(source, mode)
