"""Compiler unpack_ex bounds, positional-only '/', TypeAliasType edges, and _co_code_adaptive."""

import dis
import types
import typing


def check_syntax(label, src):
    try:
        compile(src, "<test>", "exec")
        print(label, "NO_ERROR")
    except SyntaxError as e:
        print(label, "SyntaxError", "too many" in str(e))


# 1. UNPACK_EX bounds (>= 256 targets before *rest) and starred syntax errors
s256 = ", ".join(f"a{i}" for i in range(256)) + ", *rest = range(257)"
s257 = ", ".join(f"a{i}" for i in range(257)) + ", *rest = range(258)"
check_syntax("unpack_ex_256", s256)
check_syntax("unpack_ex_257", s257)
for label, src in (
    ("star_in_listcomp", "[*item for item in [[1]]]"),
    ("star_in_setcomp", "{*item for item in [[1]]}"),
    ("star_in_genexp", "(*item for item in [[1]])"),
    ("dstar_in_dictcomp", "{**{} for a in [1]}"),
    ("dstar_in_call_genexp", "dict(**x for x in [{1: 2}])"),
    ("multi_star_assign", "a, *b, *c = range(5)"),
    ("top_star_assign", "*a = range(10)"),
):
    try:
        compile(src, "<test>", "exec")
        print(label, "NO_ERROR")
    except SyntaxError as e:
        print(label, "SyntaxError", e.msg)

# 2. Positional-only '/' syntax validation
for label, src in (
    ("def_leading_slash", "def f(/, a=1): pass"),
    ("def_only_slash", "def f(/): pass"),
    ("async_leading_slash", "async def f(/, a=1): pass"),
    ("lambda_leading_slash", "lambda /, a=1: None"),
    ("dup_slash", "def f(a, /, b, /): pass"),
    ("lambda_dup_slash", "lambda a, /, b, /: None"),
):
    check_syntax(label, src)

# 3. code._co_code_adaptive (dis(..., adaptive=True))
def sample(x):
    return x + 1


print("co_code_adaptive bytes:", isinstance(sample.__code__._co_code_adaptive, bytes))
insns = list(dis.get_instructions(sample, adaptive=True))
print("dis adaptive count > 0:", len(insns) > 0)

# 4. PEP 695 TypeAliasType immutability, UnionType |, __parameters__, unusual globals
try:
    typing.TypeAliasType.whatever = 1
    print("immutable NO_ERROR")
except TypeError:
    print("immutable TypeError")

type Alias1 = int
type Alias2 = str
u1 = Alias1 | Alias2
u2 = Alias1 | list[float]
u3 = list[range] | Alias1
u4 = Alias1 | typing.Any
print("u1:", isinstance(u1, types.UnionType), typing.get_args(u1), repr(u1))
print("u2:", isinstance(u2, types.UnionType), typing.get_args(u2))
print("u3:", isinstance(u3, types.UnionType), typing.get_args(u3))
print("u4:", typing.get_args(u4))


def make_generic[T, *Ts, **P]():
    type TA[T2, *Ts2, **P2] = tuple[typing.Callable[P, tuple[T, *Ts]], typing.Callable[P2, tuple[T2, *Ts2]]]
    return TA


ta = make_generic()
T2, Ts2, P2 = ta.__type_params__
print("parameters match:", ta.__parameters__ == (T2, *Ts2, P2))


class customdict(dict):
    def __missing__(self, key):
        return key


ns = customdict()
exec("type Alias = undefined\n", ns)
print("unusual_globals:", ns["Alias"].__value__)


# Spoofed class named TypeAliasType must NOT be unionable
class TypeAliasType:
    pass


try:
    _ = int | TypeAliasType()
    print("spoof_typealias: NO_ERROR")
except TypeError:
    print("spoof_typealias: TypeError")
