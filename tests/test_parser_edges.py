# Where the parsers for JSON, XML, uu data, escapes and parameter lists stop.
import ast
import binascii
import codecs
import json
import sys
import warnings
import xml.etree.ElementTree as ET
import xml.parsers.expat


def show(label, f, *args):
    try:
        r = f(*args)
    except SyntaxError as e:
        r = (type(e).__name__, e.msg, e.lineno, e.offset, e.end_lineno, e.end_offset)
    except Exception as e:
        r = '%s: %s' % (type(e).__name__, e)
    print(label, ascii(r))


for text in [r'"\u"', r'"\u1"', r'"\u12"', r'"\u123', r'"\u1234', r'"\u12345',
             r'"\u1g34"', r'"\u123g"', r'"\u123g5"', r'"\ud83d\u"', r'"\ud83d\u12"',
             r'"\ud83d\u123g"', r'"\ud83d\u1234"', r'"\ud83d\ude0"', r'"\ud83d\ude00',
             r'"\ud83d\ude0g"', r'"\ud83d\ude00"', r'"\ud83d\u12 "', '"\xe9\\u1"',
             '"\xe9\\u00\xe9\xe9"', r'"\ud83d\x"', r'"\ud83d\n"']:
    show(text.encode('latin-1'), json.loads, text)
    show('  inside', json.JSONDecoder().scan_once, '[[' + text + ']]', 0)

for data in [b'', b' ', b'#', b'#A', b'\n', '']:
    show(data, binascii.a2b_uu, data)

for text in ['<a>\ud800</a>', '<a\udfff>', '<a b="\ud800"/>', '\xe9\udc80']:
    show(ascii(text), ET.fromstring, text)
    show('  feed', ET.XMLPullParser().feed, text)
    show('  expat', xml.parsers.expat.ParserCreate().Parse, text, True)

for data in [rb'\N{}x', rb'\N{', rb'\N', rb'\N{x', rb'\N{no}', rb'\Nx', rb'a\N{DIGIT ONE}']:
    for errors in ('strict', 'replace', 'ignore'):
        show(data, codecs.decode, data, 'unicode_escape', errors)
    for source in ("'%s'", "f'%s'"):
        show('  literal', lambda: type(ast.parse(source % data.decode())).__name__)

for source in [
    'def f(a, *c: *b): 0', 'def f(d: *c): 0', 'def f(*c, d: *c): 0', 'def f(*, d: *c = 1): 0',
    'def f(**d: *c): 0', 'def f(d: *c, /): 0', 'def f() -> *c: 0', 'def f() -> : 0',
    'def f(a, a: int): 0', 'def f(a, a=3): 0', 'def f(a, *a: int): 0', 'def f(a, *a: *b): 0',
    'def f(a, **a: int): 0', 'def f(a: int, a): 0', 'def f(a, d=1, *c, d:\n int=2): 0',
    'class C:\n def f(__a, __a): 0', 'class C:\n def f(__a, _C__a): 0',
    'def f(a, a): 0\n)', 'def f(a, a):\n global a', '@(lambda q, q: 0)\ndef f(a, a): 0',
    'def f(a=(lambda b, b: 0), a=1): 0', 'lambda a, a=1: 0', 'lambda a, *a: 0',
]:
    show(source, lambda: type(ast.parse(source)).__name__)
    show('  compiled', lambda: type(compile(source, 'f', 'exec')).__name__)
    if '__a' not in source:
        show('  its tree', lambda: type(compile(ast.parse(source), 'f', 'exec')).__name__)

for source in ['class A[T: *U]: 0', 'def f[T: *U](): 0', 'type X[T: *U] = 1', 'type X = *a',
               'type X[T] = *a', 'class A[T: (*a, b)]: 0', 'class A[*T: int]: 0']:
    show(source, lambda: type(ast.parse(source)).__name__)

for pattern in ['[*a, *b]', '*a, *b', '(*a, 1, *b, *c)', '[1, [*a, *b], *c, *d]', 'A(b=[*a, *b])', '[*_]', '[*a, *a]', '[a, a, *b, *c]']:
    source = 'match x:\n case %s: 0' % pattern
    show(source, lambda: ast.dump(ast.parse(source)))
    show('  compiled', lambda: type(compile(source, 'f', 'exec')).__name__)
    show('  its tree', lambda: type(compile(ast.parse(source), 'f', 'exec')).__name__)

# A literal's kind is 'u' for that letter alone, and its first piece's.
for source in ['U"a"', 'u"a"', 'U"a" "b"', 'u"a" "b"', '"a" u"b"', 'U"a" u"b"', 'u"a" U"b"',
               'u"a" f"b"', 'U"a" f"b"', 'f"b" u"a"', 'f"{x}" u"a"', 'u"a" f"{x}"',
               'U"a" f"{x}" u"c"', 'u"" f"b"', '"" f"b"', 'u"" f"{x}"', 'u"" f""', 'u"" "a"',
               'f"" u"b"', 'f"{x}" u"" "b"', 'f"{x}" "" u"b" f"{y}"', '"" "" f"" f"b" ""',
               'f"b" ""', 'u"" "" f"{x}" "" u""', 'f"a{x}" "" "b"', 'f"a{x}b" ""']:
    show(source, lambda: ast.dump(ast.parse(source), include_attributes=True))
    show('  unparsed', lambda: ast.unparse(ast.parse(source)))

# Backslashes in f-strings: one warning for each before a brace, and one more
# for each literal piece.
for source in [r'f"\{a}\{b}"', r'f"{a:\{b}\}"', r'f"\d{a}\q"', r'f"\d\q{a}"', r'f"{a:\d\q{b}\w}\z"',
               r'f"\d\{a}"', r'f"\{a}\d"', r'f"\}}\}}"', r'f"{a:\}{b:\}"', r'f"\d{{\q"', r'"\d\q"',
               r'f"\777{a}\400"', r'rf"{a:\d{b}\}"', r'rf"{a:\}\d"', r'f"{a:\}}"']:
    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter('always')
        show(source, lambda: [n.value for n in ast.walk(ast.parse(source))
                              if isinstance(n, ast.Constant) and n.value])
    print(' ', sorted(str(w.message) for w in caught))

# Between single quotes a newline ends a format spec since CPython 3.12.4.
EXPECTED = [
    ('f"{a:x\n}"', ['x']),
    ('f"{a:\n}"', []),
    ('f"{a!r:x\n \n }y"', ['y', 'x']),
    ('f"{a:{b:\n}}"', []),
    ('f"{a:>\n {b} {c}\n}z"', ['z', '>']),
    ('f"{a:>\n  {b}x}"', ("f-string: expecting '}', or format specs", 2, 6)),
    ('z = f"{a:{b}\n}"', ('unterminated f-string literal (detected at line 1)', 1, 5)),
    ('f"{a:(d,)\nw>{b}}"', ("f-string: expecting '}', or format specs", 2, 1)),
    ('z = f"{a:x\n ,}"', ("f-string: expecting '}', or format specs", 2, 2)),
]
for source, expected in EXPECTED:
    try:
        got = [n.value for n in ast.walk(ast.parse(source)) if isinstance(n, ast.Constant)]
    except SyntaxError as e:
        got = e.msg, e.lineno, e.offset
    if got != expected and sys.version_info >= (3, 12, 4):
        print('a newline in a spec', ascii(source), got)
