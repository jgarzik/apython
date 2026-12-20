# _sre's small functions, and what format() makes of text with no UTF-8.
import _sre
import re
from decimal import Decimal


def t(name, f, *a):
    try:
        print(name, ascii(f(*a)))
    except Exception as e:
        print(name, type(e).__name__, ascii(str(e)))


for f in (_sre.ascii_tolower, _sre.unicode_tolower, _sre.ascii_iscased, _sre.unicode_iscased):
    for v in (-1, -2**31, 2**31 - 1, 0x110000, 0xe9, 0xc9, 65, 2**31, -2**70, 1.5):
        t(f.__name__, f, v)

T = type(_sre.template(None, ["a", 1, "b"]))
print(T, T.__module__, type(re._compile_template(re.compile("(a)"), r"\1")) is T)
print(repr(_sre.template(None, ["a"])).startswith("<_sre.SRE_Template object at 0x"))
t("new", T)
t("subclass", type, "X", (T,), {})
t("attribute", setattr, _sre.template(None, ["a"]), "a", 1)
for v in (["a", 1], [], ["a", -1, "b"], ("a",)):
    t("template", _sre.template, None, v)

for spec in ("\ud800<5", "<\ud800", "\udcff", "a\udcff\udcfe", "\xe9>5", "\0>5"):
    t("format", format, Decimal(2), spec)
