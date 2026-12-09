# Differential regression test for CPython 3.12.10+ compiler fixes:
# - on-the-fly `from __future__ import barry_as_FLUFL` without compiler flags (gh-125331)
# - exact line/column span for invalid escape and invalid octal escape warnings/errors (gh-116042)

import __future__
import sys
import warnings

# With explicit CO_FUTURE_BARRY_AS_BDFL flag (works on all 3.12.x)
compile("from __future__ import barry_as_FLUFL\n2 <> 3", "<t>", "exec",
        __future__.CO_FUTURE_BARRY_AS_BDFL)
try:
    compile("from __future__ import barry_as_FLUFL\n2 != 3", "<t>", "exec",
            __future__.CO_FUTURE_BARRY_AS_BDFL)
    assert False
except SyntaxError as e:
    assert "Barry as BDFL" in e.msg

# Without compiler flags (CPython 3.12.10+ gh-125331)
if sys.version_info >= (3, 12, 10):
    compile("from __future__ import barry_as_FLUFL; 2 <> 3", "<t>", "exec")
    try:
        compile("from __future__ import barry_as_FLUFL; 2 != 3", "<t>", "exec")
        assert False
    except SyntaxError as e:
        assert "Barry as BDFL" in e.msg
        assert e.lineno == 1
        assert e.offset == 42

# Invalid escape / octal escape exact line and column (CPython 3.12.10+ gh-116042)
if sys.version_info >= (3, 12, 10):
    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always", category=SyntaxWarning)
        eval("'''\n\\z'''")
    assert len(w) == 1 and w[0].lineno == 2

    with warnings.catch_warnings():
        warnings.simplefilter("error", category=SyntaxWarning)
        for src, exp_line, exp_off in (
            ("'''\n\\z'''", 2, 1),
            ("'''\n\\407'''", 2, 1),
            ("\"'''''''''''''''''''''invalid\\ Escape\"", 1, 30),
            ("\"''Incorrect \\ logic?\"", 1, 14),
            ('foo = """\\q"""\n', 1, 10),
        ):
            try:
                compile(src, "<t>", "exec")
                assert False, f"expected SyntaxError for {src!r}"
            except SyntaxError as e:
                assert (e.lineno, e.offset) == (exp_line, exp_off), (
                    src, (e.lineno, e.offset), (exp_line, exp_off)
                )

print("OK")
