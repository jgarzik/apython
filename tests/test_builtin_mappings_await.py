# Differential regression tests for builtins, exec/eval custom mappings,
# traceback.__dir__, and PyCF_ALLOW_TOP_LEVEL_AWAIT.

import ast
import asyncio
import types
import warnings


# 1. Huge negative __len__ raises ValueError (not OverflowError).
class HugeNegLen:
    def __len__(self):
        return -(1 << 100)


try:
    len(HugeNegLen())
except ValueError as e:
    print("huge_neg_len", "should return >= 0" in str(e))


# 2. object.__format__ names the actual type.
class CustomFmt:
    pass


try:
    format(CustomFmt(), "s")
except TypeError as e:
    print("fmt_type", "CustomFmt" in str(e))


# 3. bool(NotImplemented) emits DeprecationWarning.
with warnings.catch_warnings(record=True) as caught:
    warnings.simplefilter("always")
    val = bool(NotImplemented)
print("notimpl_bool", val, len(caught) == 1 and issubclass(caught[0].category, DeprecationWarning))


# 4. zip(..., strict=True) propagates iterator errors instead of length mismatch.
def bad_gen():
    yield 1
    raise ZeroDivisionError("boom")


try:
    list(zip([1, 2], bad_gen(), strict=True))
except ZeroDivisionError as e:
    print("zip_strict_err", str(e))


# 5. bytearray.join rejects reentrant resize with BufferError.
ba = bytearray(b"-")


def evil_iter():
    yield b"a"
    ba.extend(b"x" * 100)
    yield b"b"


try:
    ba.join(evil_iter())
except BufferError:
    print("ba_join_buf_err", True)


# 6. traceback.__dir__ returns only the 4 tb_* attributes.
try:
    raise KeyError("k")
except KeyError as e:
    print("tb_dir", sorted(dir(e.__traceback__)))


# 7. compile() rejects unknown flags and duplicate positional/keyword args.
try:
    compile("pass", "?", "exec", 0xFF)
except ValueError as e:
    print("compile_bad_flags", "unrecognised flags" in str(e))

try:
    compile("pass", "?", "exec", mode="eval")
except TypeError:
    print("compile_dup_kw", True)


# 8. exec/eval custom mappings for globals, locals, and __builtins__.
class CustomDict(dict):
    pass


class ReadOnlyDict(dict):
    def __setitem__(self, k, v):
        raise RuntimeError("readonly")


class SetOnlyDict(dict):
    def __getitem__(self, k):
        raise LookupError("no-get")


ns = {"__builtins__": types.MappingProxyType({"x": 42})}
print("eval_mp", eval(compile("x", "t", "eval"), ns))

ns_imp = {"__builtins__": types.MappingProxyType({"__import__": lambda *a: a[0]})}
exec(compile("import foo.bar", "t", "exec"), ns_imp)
print("exec_custom_import", ns_imp["foo"])

try:
    exec(compile("import foo", "t", "exec"), {"__builtins__": types.MappingProxyType({})})
except ImportError as e:
    print("exec_missing_import", "__import__ not found" in str(e))

try:
    exec(compile("class A: pass", "t", "exec"), {"__builtins__": {}})
except NameError as e:
    print("exec_missing_build_class", "__build_class__ not found" in str(e))

try:
    exec(compile("print(1)", "t", "exec"), {"__builtins__": 123})
except TypeError:
    print("exec_int_builtins", True)

try:
    exec(compile("gname", "t", "exec"), SetOnlyDict({"gname": 1}))
except LookupError:
    print("exec_setonly_globals", True)

try:
    eval(compile("x.__reduce__()", "t", "eval"),
         {"__builtins__": types.MappingProxyType({}), "x": iter([1, 2])})
except AttributeError as e:
    print("eval_reduce_no_iter", "iter" in str(e))


class CustomLocals:
    def __getitem__(self, key):
        if key == "a":
            return 99
        raise KeyError(key)

    def keys(self):
        return ["z", "a", "m"]


print("eval_custom_locals", eval("a", {}, CustomLocals()), eval("dir()", {}, CustomLocals()))


# 9. PyCF_ALLOW_TOP_LEVEL_AWAIT.
async def arange(n):
    for i in range(n):
        yield i


co = compile("res = [x async for x in arange(3)]", "?", "exec",
             flags=ast.PyCF_ALLOW_TOP_LEVEL_AWAIT)
g = {"arange": arange, "res": None}
asyncio.run(eval(co, g))
print("top_level_await", g["res"])
