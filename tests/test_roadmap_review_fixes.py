# Differential test reproducing review findings and related gaps on main..updates:
# 1. ast.parse allows duplicate kwargs in calls/classes; compile() rejects them (even in dead code)
# 2. in-memory compile(bytes, "file.py", "exec") ignores filename spelling for comment bytes
# 3. compile() bytes/PathLike filename uses surrogateescape, rejects embedded NUL, accepts bytes subclasses
# 4. BaseException.__init__(e, ...) preserves ImportError/AttributeError metadata; subclass __init__ resets it
# 5. getattr(ModuleType("m"), "__annotations__\x00") raises AttributeError
# 6. one invalid-escape SyntaxWarning per string literal
# 7. nested tuples and non-BaseException classes in except clauses raise TypeError
# 8. compile() and UnicodeDecodeError accept general buffer-protocol objects (array) and UDE rejects str
# 9. line continuation at column 0 after block header preserves following line's indentation

import ast
import types
import warnings
from array import array


class FakePath:
    def __init__(self, p):
        self.p = p

    def __fspath__(self):
        return self.p


class MyBytes(bytes):
    pass


# 1. ast.parse vs compile() for duplicate keyword arguments (calls and classes).
tree1 = ast.parse("f(x=1, x=2)")
print("AST_CALL_DUP", len(tree1.body[0].value.keywords))
tree2 = ast.parse("class C(metaclass=M, metaclass=N): pass")
print("AST_CLASS_DUP", len(tree2.body[0].keywords))

for src in (
    "f(x=1, x=2)",
    "if False:\n    f(x=1, x=2)\n",
    "class C(metaclass=M, metaclass=N): pass",
):
    try:
        compile(src, "<t>", "exec")
        print("DUP_UNEXPECTED", src)
    except SyntaxError as e:
        print("DUP_REJECT", "keyword argument repeated: " in e.msg, e.msg)

# 2. In-memory bytes compile with non-UTF-8 comment must not depend on filename.
ns = {}
exec(compile(b"# \xff\nx = 42\n", "file.py", "exec"), ns)
print("INMEM_COMMENT_FILE", ns["x"])

# 3. Filename decoding: surrogateescape, bytes subclasses, embedded NUL rejection.
for fn in (b"a\xff", MyBytes(b"sub\xfe"), FakePath(b"p\x80"), FakePath(MyBytes(b"q\x81"))):
    c = compile("pass", fn, "exec")
    print("FN_DECODE", [hex(ord(ch)) for ch in c.co_filename])

for bad_fn in ("a\x00b", b"a\x00b", FakePath("a\x00b"), FakePath(b"a\x00b")):
    try:
        compile("pass", bad_fn, "exec")
        print("FN_NUL_UNEXPECTED", repr(bad_fn))
    except ValueError:
        print("FN_NUL_REJECT", type(bad_fn).__name__)

# 4. BaseException.__init__ vs subclass __init__ metadata preservation/reset.
ie = ImportError("old", name="x", path="y")
BaseException.__init__(ie, "new")
print("BE_INIT_IE", ie.args, ie.name, ie.path)
ie.__init__("new2", name="z")
print("IE_INIT_KW", ie.args, ie.name, ie.path)
ie.__init__()
print("IE_INIT_EMPTY", ie.args, ie.name, ie.path)

ae = AttributeError("old", name="a", obj=123)
BaseException.__init__(ae, "new")
print("BE_INIT_AE", ae.args, ae.name, ae.obj)
ae.__init__("new2")
print("AE_INIT_EMPTY", ae.args, ae.name, ae.obj)

ne = NameError("old", name="n")
BaseException.__init__(ne, "new")
print("BE_INIT_NE", ne.args, ne.name)
ne.__init__("new2")
print("NE_INIT_EMPTY", ne.args, ne.name)

# 5. Lazy module.__annotations__ must not match embedded NUL.
m = types.ModuleType("m")
try:
    getattr(m, "__annotations__\x00")
    print("MOD_NUL_UNEXPECTED")
except AttributeError:
    print("MOD_NUL_REJECT", "__annotations__\x00" in m.__dict__)

# 6. Only one invalid-escape SyntaxWarning per string literal.
with warnings.catch_warnings(record=True) as w:
    warnings.simplefilter("always", SyntaxWarning)
    compile(r"'\777\701\k'", "<t>", "eval")
print("ESC_WARN_COUNT", len(w), str(w[0].message) if w else "")

# 7. Nested tuples and non-BaseException classes in except raise TypeError.
for pat in (((ValueError,),), (ValueError, (KeyError,)), int, (ValueError, int)):
    try:
        try:
            raise ValueError()
        except pat:
            print("EXCEPT_UNEXPECTED", pat)
    except TypeError:
        print("EXCEPT_REJECT", pat)

# 8. Buffer-protocol compile() and UnicodeDecodeError.
print("COMPILE_ARRAY", eval(compile(array("B", b"40 + 2"), "t", "eval")))
ude_arr = UnicodeDecodeError("ascii", array("B", b"x"), 0, 1, "bad")
print("UDE_ARRAY", type(ude_arr.args[1]).__name__, type(ude_arr.object).__name__, ude_arr.object)
try:
    UnicodeDecodeError("ascii", "not_bytes", 0, 1, "bad")
    print("UDE_STR_UNEXPECTED")
except TypeError:
    print("UDE_STR_REJECT")

# 9. Line continuation at column 0 after block header preserves next line's indent.
ns2 = {}
exec(compile("if True:\n\\\n  y = 7\n", "t", "exec"), ns2)
print("CONT_INDENT_COL0", ns2["y"])
ns3 = {}
exec(compile("if True:\n  \\\ny = 8\n", "t", "exec"), ns3)
print("CONT_INDENT_PRE", ns3["y"])
