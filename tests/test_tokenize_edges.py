import io
import token
import tokenize
import _tokenize

# 1. Single-quoted string with line continuation
s = '"a\\\nde\\\nfg"'
toks = list(tokenize.generate_tokens(io.StringIO(s).readline))
assert toks[0].type == token.STRING and toks[0].string == s

# 2. extra_tokens=False emits exact operator types, ASYNC/AWAIT, empty NEWLINE/INDENT/DEDENT
c_toks = list(_tokenize.TokenizerIter(io.StringIO("async def f():\n    x = 1 + 2\n").readline, extra_tokens=False))
assert c_toks[0][0] == token.ASYNC and c_toks[0][1] == "async"
assert any(t[0] == token.EQUAL and t[1] == "=" for t in c_toks)
assert any(t[0] == token.PLUS and t[1] == "+" for t in c_toks)
assert any(t[0] == token.NEWLINE and t[1] == "" for t in c_toks)
assert any(t[0] == token.INDENT and t[1] == "" for t in c_toks)

# 3. IndentationError filename is '<string>'
try:
    list(tokenize.generate_tokens(io.StringIO("  a = 1\n b = 2\n").readline))
except IndentationError as e:
    assert e.filename == "<string>", e.filename
else:
    raise AssertionError("expected IndentationError")

# 4. Invalid readline return type raises TypeError
try:
    list(tokenize.generate_tokens(lambda: 42))
except TypeError:
    pass
else:
    raise AssertionError("expected TypeError for bad readline")

# 5. Trailing comment / space without trailing newline gets end=(lnum, pos+1)
t_c = list(tokenize.generate_tokens(io.StringIO("#test").readline))
assert t_c[1].type == token.NL and t_c[1].start == (1, 5) and t_c[1].end == (1, 6), t_c[1]
t_s = list(tokenize.generate_tokens(io.StringIO("\n ").readline))
assert t_s[1].type == token.NL and t_s[1].start == (2, 1) and t_s[1].end == (2, 2), t_s[1]

# 6. Invalid numeric literals and mismatched brackets in C tokenizer mode
for bad in ("0_", "1_", "1.2_", "1e2_", "1e+", "0b12", "0b", "0o8", "0x", "012", "(1+2]", "]"):
    try:
        list(_tokenize.TokenizerIter(io.StringIO(bad).readline, extra_tokens=False))
    except SyntaxError:
        pass
    else:
        raise AssertionError(f"expected SyntaxError for {bad!r}")

# 7. Continuation line with only whitespace before newline produces no INDENT
cont = "\npass\n    \\\n\npass\n"
c_cont = [(t[0], t[1]) for t in _tokenize.TokenizerIter(io.StringIO(cont).readline, extra_tokens=False)]
assert c_cont == [(token.NAME, "pass"), (token.NEWLINE, ""),
                  (token.NAME, "pass"), (token.NEWLINE, ""),
                  (token.ENDMARKER, "")], c_cont

print("OK")
