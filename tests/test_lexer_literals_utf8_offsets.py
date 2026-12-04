# Differential tests for string/bytes literal escapes & ASCII guards,
# lexer line-continuation/EOF/control-char/numeric-literal rules, and
# UTF-8 code-point SyntaxError offsets.

import warnings

# 1. Bytes literals reject raw non-ASCII bytes (normal and raw)
for label, src in [
    ("bytes_nonascii", "b'\x81'"),
    ("bytes_raw_nonascii", "br'\x81'"),
    ("bytes_utf8", 'b"foo\u0436"'),
    ("num_dot_under", "1._4"),
    ("num_dot_under_j", "1._4j"),
    ("num_u2044", "0xf\u20447"),
    ("cont_eof", "x = 1\\"),
    ("cont_nl_eof", "x = 1\\\n"),
    ("ctrl_char", 'print\x17("hi")'),
    ("utf8_offset", 'Python = "\u1e54\xfd\u0163\u0125\xf2\xf1" +'),
]:
    try:
        compile(src, "<test>", "exec")
        print(label, "NO_ERROR")
    except SyntaxError as e:
        print(label, e.msg, e.lineno, e.offset)

# 2. Empty line after indented line continuation is valid
compile("\\\npass\n        \\\n\npass\n", "<test>", "exec")
print("empty_after_cont", "OK")

# 3. Escape SyntaxWarnings (single backslash, bytes \U/\u, octal > 0o377)
for label, src in [
    ("str_bad_esc", r"'\z'"),
    ("bytes_u_esc", r"b'\u'"),
    ("bytes_U_esc", r"b'\U'"),
    ("str_oct_400", r"'\400'"),
    ("bytes_oct_400", r"b'\400'"),
]:
    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always", SyntaxWarning)
        val = eval(src)
        print(label, repr(val), [str(x.message) for x in w])
