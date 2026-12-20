# Where `*x` may stand, and what `await` and `not` may be followed by: the
# parser alone, then the compiler, then eval().
import ast
import warnings

SOURCES = [
    '*a', '*a,', '(*a)', '(*a,)', '[*a]', '{*a}', '{*a:1}', '{1:*a}', '{**a,*b}', 'f(*a)',
    'f(*a,*b)', 'f(x=*a)', 'f(**a,*b)', 'f(**a,b)', 'f(**a,**b)', 'f(*a for a in b)',
    'f(*a:=1)', 'x=*a', 'x=*a,', '*a=b', '*a,=b', '(*a)=b', '[*a]=b', 'x:*a=1', 'x:int=*a',
    'x:int=*a,', 'x+=*a', 'x+=*a,', 'x=y=*a', 'if *a:0', 'while *a:0', 'for *a in b:0',
    'for *a, in b:0', 'for x in *a:0', 'for x in *a,b:0', 'for x in *a,:0', 'with *a:0',
    'with *a,b:0', 'with a as *b:0', 'with a as *b,:0', 'with (a as *b):0', 'with a as (*b,):0',
    'with (*a,):0', 'with (*a, b):0', 'del *a', 'del *a,', 'del (*a,)', 'del [*a]', 'return *a',
    'return *a,', 'raise *a', 'raise a from *b', 'assert *a', 'assert a,*b', 'yield *a',
    'yield *a,', 'x=yield *a,', 'yield from *a', 'await *a', 'lambda:*a', 'lambda x=*a:0',
    'lambda:(*a,)', 'lambda *a:*a', 'a if *b else c', '*a if b else c', 'a if b else *c',
    '*a or b', 'a or *b', 'not *a', '-*a', 'a+*b', 'a|*b', '*a+b,', '*a|b,', '*a<b,',
    '*a and b,', '*not a,', '*a or b,', '*a if b else c,', '*lambda:0,', '*a:=1,', 'a<*b',
    'a**-*b', 'a**b**c', 'a[*b]', 'a[*b,c]', 'a[*b:c]', 'a[c:*b]', 'a[*b,c:d]', 'a[*b]=1',
    'del a[*b]', '[*a for a in b]', '{*a for a in b}', '(*a for a in b)', '{**a for a in b}',
    '[x for x in *a]', '[x for x in b if *a]', '[x for *a in b]', '[x for *a, in b]',
    '[x for a,*b in c]', '(x:=*a)', '[x:=*a]', 'f(x:=*a)', '**a', '(**a)', '[**a]', 'f(**a)',
    'print(*a,end=*b)', 'f"{*a}"', 'f"{*a,}"', 'f"{*a,b}"', 'f"{**a}"', 'f"{a:{*b}}"',
    'f"{*a=}"', 'f"{yield *a,}"', 'match *a:\n case 1:0', 'match *a,:\n case 1:0',
    'match *a,b:\n case 1:0', 'match x:\n case *a:0', 'match x:\n case *a,:0',
    'match x:\n case [*a]:0', 'match x:\n case (*a):0', 'match x:\n case 1|*a:0',
    'match x:\n case [1|*_]:0', 'match x:\n case A(*a):0', 'match x:\n case {**a}:0',
    'match x:\n case {1:*a}:0', 'match x:\n case 1 if *a:0', 'match x:\n case [*a|b]:0',
    'match x:\n case [*1]:0', 'match x:\n case [*a as b]:0', 'match x:\n case *a as b:0',
    '@*a\ndef f():0', '@*a,\ndef f():0', 'class A(*a):0', 'class A(x=*a):0', 'def f(a=*b):0',
    'def f(*,a=*b):0', 'def f(*a=1):0', 'def f(*a:*b=1):0', 'import *', 'from a import (*)',
    'from a import *,b', 'global *a', 'try:0\nexcept *a:0', 'try:0\nexcept *a as b:0',
    'try:0\nexcept **a:0', 'try:0\nexcept * *a:0', 'try:0\nexcept a,*b:0', '* a,', '**a,',
    '***a', 'f(* *a)', '[* *a]', '**a=1|*a;b', '*(a),', '*(a,b),', '**(a)', 'x=*a,*b',
    'x=a,*b,', '(a,*b)', '(*a,*b)', '((*a),b)', '[(*a)]', '(*a)()', '(*a).b', '*a.b,', '*a(b),',
    '*a[b],', '*await a,', '*-a,', '*a if *b else c,', 'await+a', 'await-a', 'await~a',
    'await not a', 'await await a', 'await (a)', 'await a.b', 'await a(b)', 'await a**b',
    'await lambda:0', 'await [a]', 'await 1', 'await "a"', '-await a', 'await', 'await *a,',
    'x=await', 'await yield', 'await a if b else c', 'await a+b', 'await ...', 'await None',
    'await a:=1', 'a await b', 'f(await a)', 'f"{await a}"', 'await {a}', 'await f"a"',
    'await`a`', 'not not a', 'a not b', 'a is not not b', 'a<not b', 'a+not b', '-not a',
    'not-a', '+not a', 'a**not b', 'a if not b else not c', '*a=*b', '*a,*b=c', '(*a),b=c',
    'a,*b=*c,', '[*a,*b]=c', 'x=(*a)', 'x=(*a),', 'x=[*a]', 'return (*a)', 'return (*a),',
    'f((*a))', 'f(*(*a))', 'f(*a=1)', 'f(a=*b,*c)', 'print *a', 'print *a,b', 'exec *a',
    'type X[*a=*b]=1',
]


def outcome(f, *args):
    try:
        f(*args)
    except SyntaxError as e:
        return e.msg, e.lineno, e.offset, e.end_lineno, e.end_offset
    return 'ok'


warnings.simplefilter('ignore')
for source in SOURCES:
    print(ascii(source), outcome(ast.parse, source))
    print('   compiled', outcome(compile, source, 'f', 'exec'))
    print('   eval', outcome(compile, source, 'f', 'eval'))
