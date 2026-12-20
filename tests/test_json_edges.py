"""json's C parts at the edges: DEL, odd items(), positions, and messages."""
import json, _json, array
from json import encoder


def t(*label, f):
    try:
        r = f()
    except Exception as e:
        r = type(e).__name__, str(e)
    print(*label, ascii(r))


# DEL is ASCII but not printable, so it is escaped; alone, first, inside, last.
for s in ("\x7f", "\x7fa", "a\x7f", "a\x7fb", "\x7f\x7f", "\x80", "a" * 40 + "\x7f", "~\x7f"):
    t("del", f=lambda: (json.dumps(s), json.dumps(s, ensure_ascii=False), json.dumps({s: 1})))
    t("del", f=lambda: (_json.encode_basestring(s), _json.encode_basestring_ascii(s)))


class D(dict):
    answer = ()

    def items(self):
        if isinstance(self.answer, Exception):
            raise self.answer
        return self.answer


class BadIter:
    def __init__(self, e):
        self.e = e

    def __iter__(self):
        raise self.e


class Pair(tuple):
    pass


for a in ([("a", 1), ("b",)], [5], [None], ["ab"], [["a", 1]], [("a", 1, 2)], [()], 5, None,
          BadIter(ValueError("v")), BadIter(TypeError("t")), KeyError("k"), [("a", 1), ("a", 2)],
          [Pair(("p", 1))], iter([("i", 1)]), {("k", 1): 0}, []):
    d = D(x=1)
    d.answer = a
    t("items", type(a).__name__, f=lambda: json.dumps(d))
    d.answer = list(a) if hasattr(a, "__next__") else a
    t("sorted", type(a).__name__, f=lambda: json.dumps(d, sort_keys=True))
e = D()
e.answer = [("not", "seen")]
t("empty", f=lambda: json.dumps(e))

for s in ("", "a", 'a"', '"a"', "é", 'é"', '"\\u00e9"', '"\\x"', "\n"):
    for end in (0, 1, len(s), len(s) + 1, 99, -1, 2**63 - 1, 2**70, "x"):
        t("scan", ascii(s), end, f=lambda: _json.scanstring(s, end))
for bad in (5, None, b"a", ["a"]):
    t("type", f=lambda: _json.scanstring(bad, 0))
    t("type", f=lambda: _json.encode_basestring(bad))
    t("type", f=lambda: _json.encode_basestring_ascii(bad))
    t("type", f=lambda: _json.make_scanner(json.JSONDecoder())(bad, 0))

args = [None, str, encoder.encode_basestring, None, ":", ",", False, False, True]
for i, v in ((0, 5), (0, "a"), (4, 5), (4, None), (5, b"a"), (5, 1.5)):
    a = list(args)
    a[i] = v
    t("encoder", i, f=lambda: _json.make_encoder(*a))

loop = []
loop.append(loop)
t("deep list", f=lambda: json.dumps(loop, check_circular=False))
loop = {}
loop["a"] = loop
t("deep dict", f=lambda: json.dumps(loop, check_circular=False))
t("deep text", f=lambda: json.loads("[" * 100000))
t("deep text", f=lambda: json.loads('{"a":' * 100000))
