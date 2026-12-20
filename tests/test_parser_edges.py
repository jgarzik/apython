# Where the parsers for JSON, XML, uu data, escapes and parameter lists stop.
import ast
import binascii
import codecs
import json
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
