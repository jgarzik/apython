# What str.format, _string.formatter_parser and % say of a format that is not
# one, and which fields they get through first.
import _string

VALUES = (1.5, 12345, 'abcdef', [3])


class Seen:
    def __format__(self, spec):
        print('  formatted with', ascii(spec))
        return '<%s>' % spec


def show(label, f, *args):
    try:
        r = f(*args)
    except Exception as e:
        r = '%s: %s' % (type(e).__name__, e)
    print(label, ascii(r))


FORMATS = [
    '{', '}', 'a{', 'a}b', '{0', '{0:', '{0!', '{0!r', '{0!rx', '{0!r:', '{!}',
    '{0!}', '{0!r}{', '{0[', '{0[a', '{0[a}', '{0[a]', '{3[]}', '{3[0]x}',
    '{3[0}]}', '{0:{', '{0:{}', '{0:{{}}}', '{0:}}', '{0:{1', '{a{b}', '{0{',
    '{2!s:.3}', '{2!x}', '{2!\x07}', '{2!\xe9}', '{2!\U0001f600}', '{2!r!s}',
    '{0:.}', '{0:>10.f}', '{0:.X}', '{1:.}', '{2:.}', '{3:.}', '{3:>}', '{0:.3.}',
    '{7}', '{10!r}', '{0}{9:{0}}', '{0.real}', '{0.nope}', '{2.nope}', '{0.}',
    '{0.real.}', '{0[0]}', '{1[0]}', '{2[x]}', '{2[1]}', '{3[7]}', '{3[x]}',
    '{3[-1]}', '{x}', '{0[99999999999999999999]}', '{99999999999999999999}',
    '{:{}}', '{}{0}', '{0}{}', '{0:{}}', '{:{0}}', '{1:{1!r:>9}d}', '{1:{2!x}}',
    '{0:{0:{0}}}', '{1:>{3[0]}{4}}', '{', '{{}', '{}}', '{{{0}}}', '{0:{{}',
]
for text in FORMATS:
    show(ascii(text), text.format, *VALUES)
    show('  map', text.format_map, {'x': Seen(), '0': 1})
print('{0:{1}{{}}}'.format(Seen(), 5))
show('order', 'x{0:a}{0:b'.format, Seen())
show('nested', '{x:{x:q}}'.format_map, {'x': Seen()})
show('subclass', type('S', (str,), {})('{0[0]}').format, 5)


def parse(text):
    out = []
    try:
        for piece in _string.formatter_parser(text):
            out.append(piece)
    except ValueError as e:
        out.append(str(e))
    return out


for text in FORMATS + ['a{{b}}c', '{a[:!}]:x}', '{a!r:{b:{c}}}z', '{0!r}', '']:
    print(ascii(text), ascii(parse(text)))

PERCENT = [
    '%', '%.', '%5', '%5.', '%.5', '%-', '%l', '%ld', '%lld', '%hld', '%y', '%\t',
    '%\x7f', '%\xe9', '\xe9\u20ac%\u20ac', '%5.2y', '%.2%', '%5%', '%*', '%.*',
    '%.3*d', '%3*d', '%.c', '%.0c', '%5.0c', '%-5c|', '%.1s', '%z %', '%.%',
]
for text in PERCENT:
    for args in (65, ('x',), (3, 65), ('x', 5), ()):
        show(ascii(text), text.__mod__, args)
for text in [t.encode('latin-1') for t in PERCENT if '\u20ac' not in t and '\xe9' not in t]:
    for args in (65, (b'x',), (3, 65), ()):
        show(text, text.__mod__, args)
for spec in 'efgEFG':
    show(spec, ('%' + spec).__mod__, 'x')
    show(spec, ('%' + spec).encode().__mod__, b'x')
    show(spec, ('%5.1' + spec).encode().__mod__, {})


# What is wrong with a spec, in the order it is looked for, and of which type.
class I(int):
    pass


class S(str):
    pass


class F(float):
    pass


class O:
    pass


for value in ('ab', 5, 2.5, 1j, True, 10**30, I(5), S('x'), F(1.5), O(), [], None):
    for spec in (',', '_', ',s', '_s', '9', ',9', '_d', ',x', '_x', ',A', ',c', '_n', ',%',
                 ',\xe9', '\x00', 'a\x00b', '>\x000', '5\x00', ',\x00', '_\x01', ',_', '.3,',
                 '#,', '+,', 'z,', '=10,', ',\x7f', '\xe9', ',.2', '0.', '.5x9', 'a b', 'a' * 300,
                 '9' * 30, '.' + '9' * 30, 's', '010_'):
        show(type(value).__name__ + ' ' + ascii(spec)[:30], format, value, spec)

# A complex with no real part to show gives the sign to the imaginary one.
for value in (1j, -1j, 0j, complex(-0.0, 1), complex(0, -0.0), 2 + 3j):
    for spec in ('+', ' ', '-', '>10', '+.2', '+,', '+g', ' ,', ',', 'z+', '<+8'):
        show(value, format, value, spec)

for spec in (b'\x80%y', b'%0\xc2', b'%00\xff', b'%.0\xc2', b'%10\xc2', b'%-05\xc2', b'%l\xc2',
             b'%5l\xc2', b'%.\xc2', b'%05\xc2', b'\xe9\xe9%\x01', b'%100\x7f', b'%5.2\xc2\xb2|%'):
    show(spec, lambda: spec % 1)
