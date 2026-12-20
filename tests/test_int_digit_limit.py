# sys.set_int_max_str_digits: every way from an int to decimal text and back
# keeps to the limit, exactly, and says what it is.
import json
import sys


def attempt(name, f, *args):
    try:
        r = f(*args)
    except (ValueError, SyntaxError) as e:
        print(name, type(e).__name__,
              (e.msg, e.lineno, e.offset) if isinstance(e, SyntaxError) else e)
    else:
        print(name, len(r) if isinstance(r, (str, bytes)) else r.bit_length())


class Int(int):
    pass


TO_TEXT = [
    ('repr', repr), ('str', str), ('f', lambda x: f'{x}'), ('%d', lambda x: '%d' % x),
    ('%i', lambda x: '%i' % x), ('%u', lambda x: '%u' % x), ('%r', lambda x: '%r' % x),
    ('%a', lambda x: '%a' % x), ('%s', lambda x: '%s' % x), ('%09d', lambda x: '%09d' % x),
    ('b%d', lambda x: b'%d' % x), ('b%r', lambda x: b'%r' % x),
    ('d', lambda x: format(x, 'd')), (',d', lambda x: format(x, ',d')),
    ('_', lambda x: format(x, '_')), ('+', lambda x: format(x, '+')),
    ('n', lambda x: format(x, 'n')), ('>9', lambda x: format(x, '>9')),
    ('sub', lambda x: repr(Int(x))), ('subd', lambda x: format(Int(x), 'd')),
    ('list', lambda x: repr([x])), ('json', json.dumps),
    ('x', lambda x: format(x, 'x')), ('#o', lambda x: format(x, '#o')),
    ('b', lambda x: format(x, 'b')), ('%x', lambda x: '%x' % x), ('hex', hex),
]

for limit in 4300, 700, 0:
    sys.set_int_max_str_digits(limit)
    n = limit or 5000
    for value in 10 ** (n - 1), 10 ** n - 1, 10 ** n, 10 ** (n + 1), 10 ** (n + 40), 1 << 20000:
        for v in value, -value:
            for name, f in TO_TEXT:
                attempt(name, f, v)
    for k in n - 1, n, n + 1, 2 * n:
        text = '7' * k
        attempt('int', int, text)
        attempt('-int', int, '-' + text)
        attempt('_int', int, '7_' * (k - 1) + '7')
        attempt('bytes', int, text.encode())
        attempt('base 7', int, '6' * k, 7)
        attempt('base 16', int, text, 16)
        attempt('base 32', int, text, 32)
        attempt('json', json.loads, text)
        attempt('eval', eval, text)
        attempt('eval _', eval, '7_' * (k - 1) + '7')
        attempt('eval -', eval, '-' + text)
        attempt('eval hex', eval, '0x' + text)
        attempt('eval zeros', eval, '0' * k)
        attempt('eval imaginary', lambda s: repr(eval(s)), '0' * k + '1j')
