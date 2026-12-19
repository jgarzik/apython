"""_tokenize.TokenizerIter: the tokens, positions and lines it answers, every
error it words, what it does after one, and its warnings."""
import io
import threading
import tokenize
import warnings

import _tokenize


def run(source, extra=True, encoding=None, limit=60):
    if isinstance(source, str):
        readline = io.StringIO(source, newline="").readline
    else:
        readline = io.BytesIO(source).readline
    kw = {} if encoding is None else {"encoding": encoding}
    try:
        it = _tokenize.TokenizerIter(readline, extra_tokens=extra, **kw)
        for i, token in enumerate(it):
            if not extra and token[0] in (0, 6):
                token = token[:4]   # 3.12 patch releases differ in the line
            print("  ", token)
            if i > limit:
                break
    except SyntaxError as e:
        print("  ", type(e).__name__, e.args, e.msg, e.lineno, e.offset,
              e.end_lineno, e.end_offset, repr(e.text), e.filename)
    except Exception as e:
        print("  ", type(e).__name__, e)


def show(source, **kw):
    for extra in (True, False):
        print(repr(source)[:100], extra, kw or "")
        with warnings.catch_warnings(record=True) as caught:
            warnings.simplefilter("always")
            run(source, extra, **kw)
        for w in caught:
            print("   warned", w.category.__name__, w.message, w.lineno, w.filename)


print("== tokens")
for source in (
        "a", "a\n", "a = 1\r\nb\r\n", "x=(1,\n  2)\n", "# c\n\nx # d\n",
        "if x:\n    y\n    if z:\n\tw\nv\n", "if x:\n  y\n\n  # c\n  z\n",
        "a\\\n + b\n", "  \\\n  a\n", "\fa\n", "if 1:\n \f  b\n",
        "async def f(): await g\n", "asynch awaits\n",
        "a<>b!=c->d:=e...f.g**h**=i//j//=k<<l<<=m>>n>>=o\n",
        "~a@b@=c%d%=e&f&=g|h|=i^j^=k+l+=m-n-=o*p*=q/r/=s==t<u<=v>w>=x;y,z:!\n",
        "a$b?c`d\n",
        "0 00 0_0 12 1_000 0x1F 0o17 0b101 1. .5 1.5 1e5 1E+5 1e-5j 1j 0j 1..a\n",
        "'a' \"b\" '''c''' \"\"\"d\ne\"\"\" b'f' Rb'g' u'h' r'\\' i'\n",
        "'a\\\nb' ''\n", "''\n", "caf\u00e9 = '\u20ac\U0001f600'; \u00b5 = 2\n",
        "f'' f'a' f'{a}' f'{a!r:>{w}}' rf'\\{a}' F'{{}}' f'\\N{DASH}{b}'\n",
        "f'{a=}' f'{a:%H:%M}' f'{a[\"b\"]}' f'{f\"{f'x'}\"}'\n",
        "f'''a\nb{c\n}d\n{e:\n}'''\n", "f'{a:\n}'\n", "f'{lambda x: 1}'\n",
        "f'{{a}}}}{{{b}'\n"):
    show(source)

print("== errors")
for source in (
        "(", "(\n\n", "[1,\n", "'abc", "'abc\n", "'''abc\nd", "f'abc", "f'''abc\nd",
        "f'{a'", "f'{a", "f'{'", "f'}'", "f'{a)}'", "f'{a:{b:{c:{d}}}}'",
        "  a\n b\n", "if 1:\n\ta\n        b\n", "if 1:\n        a\n\tb\n",
        "a \\ b\n", "\\", "a\\", ")", "(]", "(\n]", "f'{(}'",
        "0777", "09", "0_", "1__0", "0x", "0xg", "0x_", "0b12", "0b2", "0o8", "0o18",
        "1e+", "1_a", "1a", "1.a", "1jx", "0xfg", "1e", "12for", "1if x else y",
        "0xfor x", "1or 2", "1in x", "1and x", "1not in x", "1is x", "1elsewhere",
        "a\0b\n", "x\u00a0y", "x = \u20ac", "\u00b7a", "a\x01", "\x7f", "a\u200bb",
        "f'\\{a}'"):
    show(source)

print("== too many")
for source in ("(" * 201, "\n".join(" " * i + "if x:" for i in range(102)),
               "f'{" * 2 + "f\"{" * 160):
    for extra in (True, False):
        try:
            print(len(list(_tokenize.TokenizerIter(
                io.StringIO(source).readline, extra_tokens=extra))))
        except SyntaxError as e:
            print(type(e).__name__, e.msg, e.lineno, e.offset)

print("== readline")
show(b"a = '\xe2\x82\xac'\n", encoding="utf-8")
show(b"a = '\xff'\n", encoding="utf-8")
show(b"a = '\xe9'\n", encoding="latin-1")
show(b"a\n", encoding="no-such")
show(b"a\n")
show("a\n", encoding="utf-8")
show("a = '\ud800'\n")


def failing():
    raise KeyError("stop")


def lines(*args):
    it = iter(args)
    return lambda: next(it)


for f in (failing, lines("a\n", "b"), lines("a", "b\n"), lines("a\n", "", "b\n"),
          lines("x y\n z\n"), lines("(a\n", "b)\n"), lambda: 5):
    try:
        for token in _tokenize.TokenizerIter(f, extra_tokens=True):
            print("  ", token)
    except Exception as e:
        print("  ", type(e).__name__, e)

print("== the object")


def attempt(f, *args, **kw):
    try:
        r = f(*args, **kw)
        print(type(r).__name__)
    except Exception as e:
        print(type(e).__name__, e)


T = _tokenize.TokenizerIter
print(T, T.__module__, T.__mro__)
attempt(T)
attempt(T, failing)
attempt(T, failing, True)
attempt(T, 5, extra_tokens=1)
attempt(T, failing, extra_tokens=1, encoding=5)
attempt(T, failing, extra_tokens=1, encoding="a\0b")
attempt(T, failing, extra_tokens=1, other=2)
attempt(type, "S", (T,), {})
it = T(lines("a\n"), extra_tokens=True)
print(iter(it) is it, len(list(it)), list(it))
for _ in range(2):
    try:
        next(it)
    except StopIteration as e:
        print(repr(e))

print("== after an error")
for source in ("a 0xg b\n", "'a b\n", "a \\ b\n", "u'\u00b7\n", "1_)\n"):
    it = T(io.StringIO(source).readline, extra_tokens=False)
    for _ in range(8):
        try:
            print("  ", next(it))
        except (SyntaxError, UnicodeDecodeError) as e:
            print("  ", type(e).__name__, e)
        except StopIteration:
            break

print("== a warning that is an error")
with warnings.catch_warnings():
    warnings.simplefilter("error")
    run("f'\\{a}'")
    run("1if x else y", False)

print("== long lines")
long = "x" * 30000 + " = '" + "y" * 50000 + "'\n"
print([(t[0], len(t[1]), t[2:4], len(t[4])) for t in
       T(lines(long, "'''\n", *["z" * 999 + "\n"] * 40, "'''; b\n"), extra_tokens=True)])
nested = "f'''{a}\n" + "b{c\n}" * 3000 + "'''\n"
print(len(list(T(io.StringIO(nested).readline, extra_tokens=True))))

print("== there and back")
source = b"def f(a):\n    # c\n    return a + [1, 'b']\n\n\nf(2)\n"
tokens = list(tokenize.tokenize(io.BytesIO(source).readline))
print(tokenize.untokenize(tokens) == source)

# One object for several threads: each token goes to one of them, or a step is
# refused while another runs.  Nothing is lost and nothing comes twice.
it = T(io.StringIO("a b c\n" * 3000).readline, extra_tokens=True)
got = []


def take():
    while True:
        try:
            got.append(next(it))
        except ValueError:
            pass
        except StopIteration:
            return


threads = [threading.Thread(target=take) for _ in range(4)]
for th in threads:
    th.start()
for th in threads:
    th.join()
print(len(got), len(set(got)))
