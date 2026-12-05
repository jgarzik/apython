import os
import subprocess
import sys
import tempfile
import warnings

# 1. Invalid escape SyntaxWarning emitted even when syntax error follows
with warnings.catch_warnings(record=True) as w:
    warnings.simplefilter("always", category=SyntaxWarning)
    try:
        eval("'\\e' $")
    except SyntaxError:
        pass
print("warn_on_err:", len(w), w[0].category.__name__, str(w[0].message))

# 2. -Werror upgrades invalid escape SyntaxWarning to SyntaxError with span
r = subprocess.run(
    [sys.executable, "-Werror", "-c", 'foo = """\\q"""\n'],
    capture_output=True, text=True
)
werr_lines = r.stderr.splitlines()[-3:]
assert werr_lines[1].strip() and set(werr_lines[1].strip()) == {"^"}
if sys.version_info < (3, 12, 10):
    assert werr_lines[1] == "          ^^^^^^^^", repr(werr_lines[1])
print("werror_rc:", r.returncode, werr_lines[0], werr_lines[2])

# 3. Null byte in script file carries lineno and text up to NUL
with tempfile.NamedTemporaryFile("wb", suffix=".py", delete=False) as tf:
    tf.write(b"x = '\x00' ignored\n")
    p1 = tf.name
try:
    r2 = subprocess.run([sys.executable, p1], capture_output=True, text=True)
    print("nul_rc:", r2.returncode, r2.stderr.splitlines()[-2:])
finally:
    os.unlink(p1)

# 4. Invalid UTF-8 bytes in SyntaxError.text use U+FFFD replacement
try:
    compile(b'Python = "\xcf\xb3\xf2\xee\xed" +', "<t>", "exec")
except SyntaxError as e:
    print("utf8_repl:", repr(e.text.rstrip("\n")), e.lineno, e.offset)

# 5. Multiline f-string syntax errors (empty expr & missing comma inside debug)
for src in [
    'foo = f"""{}\n"""',
    'f"""\n\n\n            {\n            6\n            0="""',
    '"\\\n"(1 for c in I,\\\n\\',
    'foo(a, z\n        for z in\n            range(10), b, c)\n',
]:
    try:
        compile(src, "<t>", "exec")
    except SyntaxError as e:
        print("se:", repr(e.msg), e.lineno, e.offset, e.end_lineno, e.end_offset)
