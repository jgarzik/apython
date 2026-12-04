# Differential test for compile()/eval()/exec() API edge cases:
# NUL bytes, bytes-like/memoryview sources, filename decoding, UTF-8 validation,
# and decimal int literal digit-limit diagnostics.

import ast
import sys


class FakePath:
    def __init__(self, path):
        self.path = path

    def __fspath__(self):
        return self.path


class MyStr(str):
    pass


# 1. NUL bytes in str, bytes, memoryview, and AST-only mode.
for src in ("123\x00", b"123\x00", memoryview(b"123\x00"), bytearray(b"123\x00")):
    try:
        compile(src, "<dummy>", "eval")
        print("UNEXPECTED_OK", type(src).__name__)
    except SyntaxError as e:
        print("NUL_COMPILE", type(src).__name__, "cannot contain null" in e.msg)

try:
    compile("1\x00", "<dummy>", "exec", ast.PyCF_ONLY_AST)
    print("UNEXPECTED_OK_AST")
except SyntaxError as e:
    print("NUL_AST", "cannot contain null" in e.msg)

# 2. Non-NUL-terminated slices of memoryview and bytearray in compile/eval/exec.
for mv in (memoryview(b"123\x00")[1:-1], memoryview(b"1234")[1:-1], memoryview(b"$23$")[1:-1]):
    print("MV_COMPILE", eval(compile(mv, "<dummy>", "eval")))

print("MV_EVAL", eval(memoryview(b"1234")[1:-1]))
ns = {}
exec(memoryview(b"ax = 123")[1:-1], ns)
print("MV_EXEC", ns["x"])

ba = bytearray(b"40 + 2")
print("BA_EVAL", eval(ba))
ns2 = {}
exec(bytearray(b"y = 99"), ns2)
print("BA_EXEC", ns2["y"])

# Released memoryview raises TypeError.
mv_rel = memoryview(b"1+1")
mv_rel.release()
try:
    compile(mv_rel, "<dummy>", "eval")
except TypeError:
    print("MV_RELEASED_OK")

# 3. Filename handling: str, str subclass, bytes, os.PathLike; reject bytearray/memoryview/list.
for fn in ("file.py", MyStr("sub.py"), b"bytes.py", FakePath("path.py"), FakePath(b"bpath.py")):
    code = compile("pass", fn, "exec")
    print("FN_OK", code.co_filename)

for bad_fn in (bytearray(b"file.py"), memoryview(b"file.py"), list(b"file.py"), 123):
    try:
        compile("pass", bad_fn, "exec")
        print("FN_UNEXPECTED", type(bad_fn).__name__)
    except TypeError:
        print("FN_REJECT", type(bad_fn).__name__)

# 4. Invalid UTF-8 bytes without coding cookie raises SyntaxError.
try:
    compile(b"x = '\xff'\n", "bad_utf8.py", "exec")
    print("UTF8_UNEXPECTED")
except SyntaxError as e:
    print("UTF8_SYNTAX", "Non-UTF-8" in e.msg or "codec" in e.msg)

# 5. Huge decimal integer literal diagnostic mentions hexadecimal.
old_limit = sys.get_int_max_str_digits()
try:
    sys.set_int_max_str_digits(640)
    try:
        compile("a = 1\nb = " + ("9" * 641), "<long_int>", "exec")
        print("LONGINT_UNEXPECTED")
    except SyntaxError as e:
        print("LONGINT", e.lineno, "Exceeds the limit" in e.msg, "Consider hexadecimal" in e.msg)
finally:
    sys.set_int_max_str_digits(old_limit)
