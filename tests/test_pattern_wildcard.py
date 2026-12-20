# `_` is the wildcard whatever follows it, so it names no class and no value.
for pattern in ("_()", "_(1)", "_(a=1)", "_.a", "_.a()", "[_()]", "(_(1))", "{1: _(1)}",
                "A(_(1))", "A(b=_(1))", "_() as z", "_ ()", "1 | _()", "*_(), 1", "_[0]", "_ | 1",
                "_a()", "_a.b", "__()", "A(_=1)", "A(_)", "[_, *_]", "_ as z", "a._", "a._()"):
    try:
        compile("match x:\n case %s: pass\n" % pattern, "<s>", "exec")
    except SyntaxError as e:
        print(pattern, e.msg, e.lineno, e.offset, e.end_lineno, e.end_offset)
    else:
        print(pattern, "ok")
