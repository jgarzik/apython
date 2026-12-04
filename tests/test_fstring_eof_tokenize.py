# Differential test for f-string diagnostics, EOF/line-continuation text/offset,
# and tokenize unindent offset.

import io
import tokenize


def check_syntax(src, mode="eval"):
    try:
        compile(src, "<test>", mode)
        return ("OK",)
    except SyntaxError as e:
        return (type(e).__name__, e.msg, e.lineno, e.offset, e.text)


# 1. F-string comments eating closing brace.
for s in ("f'{1#}'", "f'{#}'", "f'one: {1#}'", "f'{1# one} {2#}'"):
    r = check_syntax(s)
    print("COMMENT", s, r[0], "'{' was never closed" in r[1])

# 2. Invalid backslashes in eval / f-string expressions.
for s in ("\\", "f'{\\'a\\'}'", "f'{\\}'", "rf'{\\'a\\'}'", "rf'{\\}'"):
    r = check_syntax(s)
    print("BACKSLASH", s, r[0], "unexpected character after line continuation" in r[1])

# 3. Mismatched brackets inside f-string expressions.
for s in ("f'{((}'", "f'{a[4)}'", "f'{a(4]}'", "f'{a[4}'", "f'{a(4}'"):
    r = check_syntax(s)
    print("MISMATCH", s, r[0], r[1])

# 4. Unterminated inner string literals inside f-string expressions.
for s in ('f\'{"x\'', 'f\'{"x}\'', 'f\'{("x\'', 'f\'{("x}\''):
    r = check_syntax(s)
    print("UNTERM_INNER", s, r[0], "unterminated string literal" in r[1])

# Closed inner string with missing outer brace still expects '}'.
r = check_syntax('f\'{"x"\'')
print("CLOSED_INNER_NO_BRACE", r[0], r[1])

# 5. Unparenthesized lambda and invalid expressions inside f-string fields.
for s in ("f'{lambda x:x}'", "f'{lambda :x}'", "f'{lambda *arg, :x}'",
          "f'{1, lambda:x}'", "f'{lambda x:}'", "f'{lambda :}'"):
    r = check_syntax(s)
    print("LAMBDA", s, r[0], r[1])

for s in ("f'{+ lambda:None}'", "f'{3:{{>10}'", "f'{1=}{;'", "f'{1=}{+;'", "f'{1=}{2}{;'"):
    r = check_syntax(s)
    print("EXPECT_EXPR", s, r[0], r[1])

for s in ("f'{a $ b}'", "f'{1=}{1;'", "f'{1=}{1;}'"):
    r = check_syntax(s)
    print("EXPECT_DELIM", s, r[0], r[1])

r = check_syntax("F'{[F'{:'}[F'{:'}]]]'")
print("EMPTY_COLON", r[0], r[1])

# 6. EOF / unterminated triple-quoted string and line-continuation text/offset.
r = check_syntax("ä = '''thîs is \na \ntest", "eval")
print("EOFS", r[0], r[1], r[2], r[3], repr(r[4]))

r = check_syntax("x = 1\nz = f\"\"\"\nabc", "exec")
print("FSTR_TQ", r[0], r[1], r[2], r[3], repr(r[4]))

r = check_syntax("ä = 5\\", "exec")
print("CONT_EOF", r[0], r[1], r[2], r[3], repr(r[4]))

# 7. tokenize unindent IndentationError offset and text.
src = b"def k(x):\n    x += 2\n  x += 5\n"
try:
    list(tokenize.tokenize(io.BytesIO(src).readline))
except IndentationError as e:
    print("TOKENIZE_UNINDENT", e.msg, e.lineno, e.offset, repr(e.text))
