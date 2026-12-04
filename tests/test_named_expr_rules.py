# Differential tests for PEP 572 named expression grammar, inner-loop
# rebinding, mangled error names, and comprehension-in-lambda nonlocal scoping.

# 1. Unparenthesized := grammar rejections
bad_cases = [
    ("bare_stmt", "x := 0"),
    ("assign_rhs", "x = y := 0"),
    ("param_default", "def f(a = b := 1): pass"),
    ("param_annot", "def f(a: b := 1 = 2): pass"),
    ("kwarg_val", "f(a=b := 1)"),
    ("nested_lambda", "(x := lambda: y := 1)"),
    ("lambda_lhs", "(lambda: x := 1)"),
    ("comp_target_parens", "[i := 0, j := 1 for i, j in [(1, 2)]]"),
    ("inner_loop_list", "[i for i in range(3) if (j := 0) for j in range(3)]"),
    ("inner_loop_unpack", "[i for i in range(3) if (j := 0) for j, k in [(0, 1)]]"),
    ("inner_loop_set", "{i for i in range(3) if (j := 0) for j in range(3)}"),
    ("inner_loop_dict", "{i: 1 for i in range(3) if (j := 0) for j in range(3)}"),
    ("mangled_rebind", "class Foo:\n  def bar(self):\n    [[(__x:=2) for _ in range(2)] for __x in range(2)]"),
]
for label, src in bad_cases:
    try:
        compile(src, "<test>", "exec")
        print(label, "NO_ERROR")
    except SyntaxError as e:
        if label in ("lambda_lhs", "comp_target_parens"):
            print(label, e.msg, e.lineno)
        else:
            print(label, e.msg, e.lineno, e.offset)

# 2. Comprehension walrus targeting an enclosing lambda's nonlocal parameter
cases = [
    ("rebind", "[x := i for i in range(3) if (x := i) or not x]"),
    ("filter", "[x := i for i in range(3) if x or not x]"),
    ("body", "[x for i in range(3) if (x := i) or not x]"),
    ("nested", "[j for i in range(3) if x or not x for j in range(3) if (x := i)][:-3]"),
]
for label, comp in cases:
    ns = {}
    exec(f"result, x = (lambda x=1: ({comp}, x))()", ns)
    print("lambda_" + label, ns["result"], ns["x"])

# 3. Valid match subject with unparenthesized walrus
match m := 42:
    case 42:
        print("match_walrus", m)
