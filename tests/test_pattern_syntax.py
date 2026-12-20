# What a pattern may hold, in the parser, the compiler, and the compiler given
# a tree; and the messages that name something, with names of every length.
import ast
import warnings

PATTERNS = [
    'A(__debug__=1)', 'A(a=1,__debug__=x)', '__debug__', '[__debug__]', '{**__debug__}',
    '*__debug__,', '1 as __debug__', '__debug__.x', 'A(x=__debug__)', 'A(_=1)', '{**_}',
    '{f"a":1}', '{f"{a}":1}', 'f"a"', 'f"{a}"', '{"a" f"b":1}', '{f"a":1,f"a":2}',
    '{f"a":1,"b":2,**r}', '{1:2,f"":x}', '{-f"a":1}', '{a:1}', '{(1):1}', '{a.b:1}', '{1+2j:1}',
    '{f"a" "b":*x}', 'A(f"a")', '[f"a"]', 'f"a"|1', 'f"a" as b', '{b"a":1}', '{None:1}',
    '{-1:1}', '{a():1}', '{[1]:1}', '{1:1,1:2}', '-f"a"', '{"a":1,"a":2}', '{**r,1:2}',
    '{**r,}', '{f"a":1 as x,"z":x}', '-(1)', '1+(2j)', '-(1)+2j', '{-(1):1}', '{1+(2j):1}',
    'not a', 'lambda:1', '[1] [0]', '1 .real', '"a".b', '{"a".b:1}', '1()', 'f"a"()', 'A.b()',
    '(A)()', 'a.b', 'a .b|c', '"a" "b"', '...', '{...:1}', 'await a', '`', '-1j', '-1j+1', '+1',
    '~1', '--1', '1.5-2j', '{1.5-2j:1,1.5-2j:2}', '{0:1,False:2}', '{0:1,0.0:2}', '{"a"*1:1}',
    '{"\\n\'":1,"\\n\'":2}', '{"\\udc80":1,"\\udc80":2}', '{b"a":1,b"a":2}', '{-1:1,-1:2}',
    '{None:1,None:2}', 'A(a=1,a=2)', '{a.b:1,a.b:2}', '{"a":f"b"}', 'A(x=f"a")', 'f"a"|f"b"',
    '{"a":x,f"b":x}', '[x,x,f"b"]', '[f"b",x,x]', 'x|f"a"', '{f"a":x}|{1:y}',
]

# N stands for the name.
NAMED = [
    'def f(N):\n global N', 'def f(N):\n nonlocal N', 'def f():\n N=1\n global N',
    'def f():\n N=1\n nonlocal N', 'def f():\n nonlocal N', 'nonlocal N',
    'def f():\n N\n global N', 'def f():\n N:int=1\n global N', 'def f():\n global N\n N:int=1',
    'def f(N,N):0', 'def f():\n global N\n nonlocal N', 'f(N=1,N=2)', 'class A[N,N]:0',
    'def f[N](): nonlocal N', '[N:=1 for N in x]', '[[(N:=1) for j in x] for N in x]',
    'class A:\n [N:=1 for j in x]', 'match x:\n case [N,N]:0', 'match x:\n case N:0\n case 1:0',
    'match x:\n case N|1:0', 'match x:\n case A(N=1,N=2):0', 'from __future__ import N',
    'def f():\n  import N\n global N', '{"N":1 for N in', 'N N', 'N = 1 N', 'f(N N)', 'del N()',
    'N()=1', '(N for N in x)=1', 'N+1=2', 'f"{N!x}"', 'f"{N!N}"', 'print N', 'exec N', '0xN',
    '"\\N{N}"', 'b"\\N"b', 'import N.N as',
    'async def f():\n [N async for N in x]\ndef g(): await N',
    'def f():\n return\nclass N:\n return 1', 'break', 'class N[T:(yield 1)]: pass',
    'x: N = yield', 'def f(): [(yield N) for N in x]', "'N", "f'{N'", "'''N", '(N', '[N)',
    'def f(*, N, **N):0', 'lambda N,N:0', 'def f(N=1,N2):0', '@N N', 'with N as N()',
    'for N() in x:0', 'N:=1', '(N.a:=1)', '(N[1]:=1)', 'import N as N.N',
    'try:0\nexcept N, N:0', 'class A:\n def f(self):\n  nonlocal N',
    'def f():\n def g():\n  nonlocal N\n global N',
    'def f():\n global N\n def g():\n  nonlocal N', 'type N[N,N]=1',
    'class N:\n from x import *\n def f(): from x import *', '\tN\n        N\n\tN', 'if N:\nN',
    'if N:\n  N\n N',
]


def outcome(f, *args):
    try:
        return f(*args)
    except SyntaxError as e:
        return e.msg, e.lineno, e.offset, e.end_lineno, e.end_offset
    except ValueError as e:
        return repr(e)


warnings.simplefilter('ignore')
for pattern in PATTERNS:
    source = 'match x:\n case %s: 0' % pattern
    tree = outcome(ast.parse, source)
    shown = ast.dump(tree) if isinstance(tree, ast.AST) else tree
    print(ascii(pattern), ascii(shown))
    for what in [source] + [tree] * isinstance(tree, ast.AST):
        r = outcome(compile, what, 'f', 'exec')
        print('   ', ascii(r if isinstance(r, (tuple, str)) else 'ok'))

for source in NAMED:
    for name in 'ab', 'a_\U00020000', 'n' * 80, 'n' * 81, '\u00e9' * 70, '\u6f22' * 120:
        r = outcome(compile, source.replace('N', name), 'f', 'exec')
        if 'future' in source:          # placed differently before 3.12.4
            r = r[0]
        print(ascii(source), len(name), ascii(r if isinstance(r, (tuple, str)) else 'ok'))

# A comment that is not UTF-8, and one that only looks like a coding line.
for source in b'# \xff\nx', b'# coding: \xff\nx', b'x # coding= \xff':
    r = outcome(compile, source, 'f', 'exec')
    print(source, r if isinstance(r, (tuple, str)) else 'ok')

key = '0x' + 'f' * 5000
print(outcome(compile, 'match x:\n case {%s: 1, %s: 2}: 0' % (key, key), 'f', 'exec'))
generic = 'def %s[T](): 0' % ('g' * 120)
print(compile(generic, 'f', 'exec').co_consts[0].co_name)
