"""PEP 634 compiler validation (SyntaxErrors) and atomic pattern bindings."""


def check_syntax_err(label, src):
    try:
        compile(src, "<test>", "exec")
        print(label, "NO_ERROR")
    except SyntaxError:
        print(label, "SyntaxError")


# 1. Wildcard forbidden in **rest and as-pattern
check_syntax_err("rest_wildcard", "match ...:\n    case {**_}:\n        pass\n")
check_syntax_err("as_wildcard", "match ...:\n    case 42 as _:\n        pass\n")

# 2. F-strings forbidden in value patterns
check_syntax_err("fstr_empty", 'match ...:\n    case f"":\n        pass\n')
check_syntax_err("fstr_interp", 'match ...:\n    case f"{x}":\n        pass\n')

# 3. Multiple starred names in sequence patterns
check_syntax_err("multi_star_open", "match ...:\n    case *a, b, *c:\n        pass\n")
check_syntax_err("multi_star_brack", "match ...:\n    case [*a, *b]:\n        pass\n")

# 4. Repeated keyword attribute in class pattern
check_syntax_err("dup_class_kw", "match ...:\n    case C(a=_, a=_):\n        pass\n")

# 5. Duplicate mapping pattern literal keys (by value equality)
check_syntax_err("dup_key_str", 'match ...:\n    case {"a": _, "a": _}:\n        pass\n')
check_syntax_err("dup_key_bool", "match ...:\n    case {0: _, False: _}:\n        pass\n")
check_syntax_err("dup_key_float", "match ...:\n    case {0: _, 0.0: _}:\n        pass\n")
check_syntax_err("dup_key_neg0", "match ...:\n    case {0: _, -0: _}:\n        pass\n")
check_syntax_err("dup_key_complex", "match ...:\n    case {0: _, 0j: _}:\n        pass\n")

# 6. Irrefutable patterns making remaining patterns unreachable
check_syntax_err("irref_or_wild", "match ...:\n    case _ | _:\n        pass\n")
check_syntax_err("irref_or_as", "match ...:\n    case (_ as x) | [x]:\n        pass\n")
check_syntax_err("irref_or_nested", "match ...:\n    case (None | _) | _:\n        pass\n")
check_syntax_err("irref_case_wild", "match ...:\n    case _:\n        pass\n    case None:\n        pass\n")
check_syntax_err("irref_case_cap", "match 42:\n    case x:\n        pass\n    case y:\n        pass\n")
check_syntax_err("irref_or_cap", 'match ...:\n    case a | "a":\n        pass\n')

# Valid: irrefutable case WITH a guard IS allowed before later cases
compile("match 1:\n    case x if x > 0:\n        pass\n    case _:\n        pass\n", "<ok>", "exec")
print("guarded_irref OK")

# 7. Multiple assignments to same name in one pattern
check_syntax_err("dup_bind_seq", "match ...:\n    case a, a:\n        pass\n")
check_syntax_err("dup_bind_map", 'match ...:\n    case {"k": a, "l": a}:\n        pass\n')
check_syntax_err("dup_bind_cls_pos", "match ...:\n    case C(x, x):\n        pass\n")
check_syntax_err("dup_bind_cls_kw", "match ...:\n    case C(x=x, y=x):\n        pass\n")
check_syntax_err("dup_bind_cls_mix", "match ...:\n    case C(x, y=x):\n        pass\n")
check_syntax_err("dup_bind_as", "match ...:\n    case a as a:\n        pass\n")
check_syntax_err("dup_bind_rest", 'match ...:\n    case {"k": a, **a}:\n        pass\n')

# 8. Alternative OR patterns binding different names
check_syntax_err("or_diff_0", 'match ...:\n    case "a" | a:\n        pass\n')
check_syntax_err("or_diff_1", "match ...:\n    case [a, [b] | [c] | [d]]:\n        pass\n")


# 9. Atomic bindings: failed pattern must not leak partial bindings into locals()
def test_atomic_or(x):
    match x:
        case (
            (a, b, c, d, 9)
            | (d, c, b, a, 10)
            | (-1, b, d, a, c)
        ):
            w = 0
    out = locals()
    del out["x"]
    return sorted(out.items())


print("atomic_hit0:", test_atomic_or(range(5)))
print("atomic_hit1:", test_atomic_or((1, 2, 3, 4, 10)))
print("atomic_hit2:", test_atomic_or((-1, 2, 4, 1, 3)))
print("atomic_miss:", test_atomic_or(range(10, 15)))


def test_atomic_nested(x):
    match x:
        case [y, (a, b, 9) | (b, a, 10), z]:
            w = 0
    out = locals()
    del out["x"]
    return sorted(out.items())


print("nested_hit:", test_atomic_nested((False, (1, 2, 9), True)))
print("nested_miss:", test_atomic_nested((False, (1, 2, 3), True)))


# 10. Runtime duplicate mapping keys (ValueError) and duplicate class attrs (TypeError)
class Keys:
    KEY = "a"


try:
    match {"a": 1, "b": 2}:
        case {Keys.KEY: y, "a": z}:
            pass
    print("dyn_dup_key NO_ERROR")
except ValueError:
    print("dyn_dup_key ValueError")


class DupMatchArgs:
    __match_args__ = ("a", "a")
    a = 1


try:
    match DupMatchArgs():
        case DupMatchArgs(x, y):
            pass
    print("dup_pos_attr NO_ERROR")
except TypeError:
    print("dup_pos_attr TypeError")


class SingleMatchArg:
    __match_args__ = ("a",)
    a = 1


try:
    match SingleMatchArg():
        case SingleMatchArg(x, a=y):
            pass
    print("dup_pos_kw_attr NO_ERROR")
except TypeError:
    print("dup_pos_kw_attr TypeError")


class NulArgs:
    __match_args__ = ("a\x00x", "a\x00y")

    def __init__(self):
        setattr(self, "a\x00x", 10)
        setattr(self, "a\x00y", 20)


match NulArgs():
    case NulArgs(u, v):
        print("nul_match_args:", u, v)

