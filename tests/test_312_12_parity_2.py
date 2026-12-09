# Differential regression test for CPython 3.12.12 parity batch 2:
# - negative AST locations accepted by compile() (gh-130775, 3.12.10+)
# - unicode_escape_decode returns original input length after mutating error handler
# - list.remove() and xml.etree.ElementTree.Element.remove() handle reentrant
#   mutation (clear / shrink) during __eq__ (gh-126033)

import ast
import codecs
import sys
import warnings
import xml.etree.ElementTree as ET


# 1. Negative AST locations (CPython 3.12.10+ gh-130775)
if sys.version_info >= (3, 12, 10):
    alias = ast.alias(name="sys", lineno=0, col_offset=0)
    for attrs in (
        {"lineno": -2, "col_offset": 0},
        {"lineno": 0, "col_offset": -2},
        {"lineno": 0, "col_offset": -2, "end_col_offset": -2},
        {"lineno": -2, "end_lineno": -2, "col_offset": 0},
    ):
        tree = ast.Module(body=[ast.Import(names=[alias], **attrs)], type_ignores=[])
        co = compile(tree, "<neg>", "exec")
        assert co is not None
print("ast neg locations ok")


# 2. unicode_escape_decode consumed length with mutating error handler
def _mutating(exc):
    if isinstance(exc, UnicodeDecodeError) and exc.object[:exc.end] == br"\x0":
        exc.object = b"\\" + exc.object[exc.end:]
        return ("\u0404", 0)
    raise exc


codecs.register_error("test.mutating_len", _mutating)
with warnings.catch_warnings():
    warnings.simplefilter("ignore", DeprecationWarning)
    res = codecs.unicode_escape_decode(br"\x0n\z", "test.mutating_len")
print("unicode_escape:", res)


# 3. list.remove when __eq__ clears the list on match -> None (no ValueError)
lst = []


class ClearTrue:
    def __eq__(self, other):
        lst.clear()
        return True


lst.extend([ClearTrue(), ClearTrue()])
lst.remove(object())
print("list.remove clear-true:", lst)


# 4. Element.remove when __eq__ clears/mutates root (CPython < 3.12.10 segfaults: gh-126033)
if sys.version_info >= (3, 12, 10):
    root = ET.Element("top")

    class ClearFalse(ET.Element):
        def __eq__(self, other):
            root.clear()
            return False

    root.extend([ClearFalse("a"), ET.Element("b")])
    try:
        root.remove(root[1])
        assert False, "expected ValueError"
    except ValueError:
        pass

    root2 = ET.Element("top")

    class ClearMatch(ET.Element):
        def __eq__(self, other):
            root2.clear()
            return True

    root2.extend([ClearMatch("a"), ClearMatch("b")])
    root2.remove(root2[1])
    assert len(root2) == 0
print("et.remove ok")
