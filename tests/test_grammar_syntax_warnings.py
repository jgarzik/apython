# Differential tests for grammar/syntax rules and compiler SyntaxWarnings:
# unparenthesized genexp in calls, duplicate kwargs, yield in comprehensions,
# except/except* ordering, del target unwrapping, IndentationError on missing
# suite, assert tuple SyntaxWarning, and missed-comma SyntaxWarnings.

import warnings

# 1. SyntaxError / IndentationError checks
cases = [
    ("genexp_trailing", "foo(x for x in range(10), 100)"),
    ("genexp_second", "foo(1, x for x in range(10))"),
    ("dup_kwarg", "f(1, x=2, *(3, 4), x=5)"),
    ("expr_assign_kw", "print(end1 + end2 = ' ')"),
    ("yield_from_tuple", "def g(): yield from (), 1"),
    ("yield_listcomp", "def g(): [(yield x) for x in ()]"),
    ("yield_setcomp", "def g(): {(yield x) for x in ()}"),
    ("yield_dictcomp", "def g(): {(yield x): 1 for x in ()}"),
    ("yield_genexp", "def g(): ((yield x) for x in ())"),
    ("except_mix1", "try: pass\nexcept ValueError: pass\nexcept* TypeError: pass"),
    ("except_mix2", "try: pass\nexcept* ValueError: pass\nexcept TypeError: pass"),
    ("bare_except_star", "try:\n  pass\nexcept*:\n  pass"),
    ("bare_except_order", "try:\n  pass\nexcept:\n  pass\nexcept ValueError:\n  pass"),
    ("del_tuple_lit", "del (1, 2)"),
    ("del_list_call", "del [f()]"),
    ("no_indent", "if 1:\nfoo()"),
    ("map_pat_rest", 'match x:\n  case {**rest, "k": v}: pass'),
    ("py2_print_bad_expr", "print {1:(foo.)}"),
]
for label, src in cases:
    try:
        compile(src, "<test>", "exec")
        print(label, "NO_ERROR")
    except SyntaxError as e:
        print(label, type(e).__name__, e.msg)

# 2. SyntaxWarning checks (assert tuple + missed comma)
warn_cases = [
    ("assert_tuple", 'assert(x, "msg")'),
    ("assert_1tuple", "assert(False,)"),
    ("assert_ok", 'assert x, "msg"'),
    ("call_tuple", "[(1, 2) (3, 4)]"),
    ("call_list", "[[1, 2] (3, 4)]"),
    ("call_set", "[{1, 2} (3, 4)]"),
    ("call_dict", "[{1: 2} (3, 4)]"),
    ("call_int", "[123 (3, 4)]"),
    ("call_str", '["abc" (3, 4)]'),
    ("subscr_set", "[{1, 2} [i, j]]"),
    ("subscr_int", "[123 [i, j]]"),
    ("subscr_lambda", "[(lambda x: x) [i, j]]"),
    ("subscr_tuple_idx", "[(1, 2) [i, j]]"),
    ("subscr_list_idx", "[[1, 2] [i, j]]"),
    ("subscr_str_idx", '["abc" [i, j]]'),
]
for label, src in warn_cases:
    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always", SyntaxWarning)
        compile(src, "<test>", "exec")
        print(label, [str(x.message) for x in w])

# 3. SyntaxWarning filtered as error promotes to SyntaxError
with warnings.catch_warnings():
    warnings.simplefilter("error", SyntaxWarning)
    try:
        compile('assert(x, "msg")', "<test>", "exec")
        print("promote", "NO_ERROR")
    except SyntaxError as e:
        print("promote", type(e).__name__, e.msg)
