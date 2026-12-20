# Literals that do not decode: the message, where in the literal it points, and
# the span and the line of text that come with it.

import warnings

warnings.simplefilter("ignore")
SOURCES = (
    "x=f'a\\N{q}b{1}'\n",
    "x=f'{1}\\N{q}'\n",
    "x=rf'\\N{q}'\n",
    "x='''a\n\\N{q}\nzz'''\n",
    "x='''a\n\\xg'''+1\n",
    "x=b'''a\n\\xg'''\n",
    "x=b'\\xg'\n",
    "x = '\xe9' '\\xg'\n",
    "f(a,\n  '\xe9\\xg')\n",
    "x=f'\xe9\\xg{1}'\n",
    "x='a' f'\\xg' 'b'\n",
    "x=f'{'\\xg'}'\n",
    "x=f'{f'\\xg'}'\n",
    "x='\\u12'\n",
    "x='\\U00110000'\n",
    "x='''\n\n\\u12\n'''\n",
    "x='\xe9\\\\\xe9\\\xe9\\xg'",
    "x='\u65e5\u672c\\n\\xg'\n",
    "x='\\\n\\xg'\n",
    "x='\U0001f600\\u1'\ny=1\n",
    "f('''\n\xe9\\xg''', 1)\n",
    "x=b'a'\\xe9\n",
    "x = b'\xe9'",
    "x = b'\u65e5\u672c' 1\n",
    "\xe9 = b'\xe9'\n",
    "x='a\n",
    "x='''a\nb",
    "x=f'{a\n",
    "x=f'''{a\n",
    'x=1\\',
    b'a\n\x00',
    b'a\x00',
    b"# coding: utf-8\nx = '\xe9'",
    b"# coding: utf-8\nx = '\xe9'\n",
    b"x = '\xe9'",
    b"x = '\xe9' + 1\n",
    b"x = 'a' '\xe9'\n",
    b"f('abc',\n '\xe9')\n",
    b'\xe9 = 1\n',
    b'#\xe9\n x',
)
for source in SOURCES:
    for mode in "exec", "eval", "single":
        try:
            compile(source, "F", mode)
            print(ascii(source), mode, "compiles")
        except SyntaxError as e:
            print(ascii(source), mode, type(e).__name__, ascii(e.args))

# The bytes of a formatted string are looked at too.
for source in b"x = f'\xe9'", b"x = f'{1}\xe9'", b"x = f'a\xff{1}'":
    try:
        compile(source, "F", "exec")
        print("compiles")
    except (ValueError, SyntaxError):
        print("refused")
