# Differential test for exception runtime edge cases and lazy module.__annotations__:
# - except tuple validates all elements even after an earlier match
# - SyntaxError(msg, info) validates 4- or 6-element info sequence
# - ImportError.__init__() resets name/path attributes to None
# - delattr on exception core slots says "may not be deleted"
# - UnicodeDecodeError stores bytes in .object while keeping original .args
# - lazy module.__annotations__ returns {} and persists in module.__dict__

import types

# 1. except tuple validates all elements even when first element matches.
try:
    try:
        raise ValueError("boom")
    except (ValueError, 42):
        print("UNEXPECTED_CAUGHT")
except TypeError:
    print("EXCEPT_TUPLE_VALIDATED")

try:
    try:
        raise ValueError("boom")
    except (ValueError, (KeyError, 42)):
        print("UNEXPECTED_NESTED")
except TypeError:
    print("EXCEPT_NESTED_VALIDATED")

# 2. SyntaxError constructor validation.
for bad in (("bad.py", 1, 2), ("bad.py", 1, 2, "x", 1), ("bad.py", 1, 2, 4, 5, 6, 7)):
    try:
        SyntaxError("bad", bad)
        print("SYNTAX_UNEXPECTED", len(bad))
    except TypeError:
        print("SYNTAX_REJECT", len(bad))

e4 = SyntaxError("m", ("f.py", 1, 2, "abc"))
e6 = SyntaxError("m", ("f.py", 1, 2, "abc", 1, 4))
print("SYNTAX_OK", e4.filename, e4.end_lineno, e6.end_lineno, e6.end_offset)

# 3. ImportError.__init__() resets name and path.
ie = ImportError("msg", name="n", path="p")
print("IE_BEFORE", ie.args, ie.name, ie.path)
ie.__init__()
print("IE_AFTER", ie.args, ie.name, ie.path)

# 4. delattr on core exception attributes.
try:
    raise IndexError(4)
except IndexError as exc:
    for attr in ("args", "__traceback__", "__cause__", "__context__"):
        try:
            delattr(exc, attr)
        except TypeError as te:
            print("DELATTR", attr, "may not be deleted" in str(te))

# 5. UnicodeDecodeError preserves bytearray in .args while .object is bytes.
ude = UnicodeDecodeError("ascii", bytearray(b"\xff"), 0, 1, "bad")
print("UDE", type(ude.args[1]).__name__, type(ude.object).__name__, ude.object)

# 6. Lazy module.__annotations__.
m = types.ModuleType("fresh_mod")
print("MOD_HAS_BEFORE", "__annotations__" in m.__dict__)
a1 = m.__annotations__
print("MOD_ANNO", a1, "__annotations__" in m.__dict__, m.__annotations__ is a1)
