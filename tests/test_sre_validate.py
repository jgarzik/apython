"""_sre.compile checks the code it is given, and re at sizes and with arguments that went wrong."""
import _sre
import re
import signal
from re import _compiler, _parser


def t(f, *a, **k):
    try:
        r = f(*a, **k)
        print(r if not isinstance(r, re.Pattern) else "compiled")
    except Exception as e:
        print(type(e).__name__, e)


def comp(code, groups=0, flags=32, pattern="x", gi={}, ig=()):
    return _sre.compile(pattern, flags, code, groups, gi, ig)


print("-- code")
for code, groups in (
        ([], 0), ([1], 0), ([0], 0), ([1], -1), ([1], 2**30 - 1), ([1], 2**30), ([16, 97, 1], 0), ([16, 1], 0),
        ([16], 0), ([17, 1, 1], 0), ([17, 2, 1], 0), ([17, 9, 1], 1), ([6, 11, 1], 0), ([6, 12, 1], 0), ([6, 1], 0),
        ([11, 0, 1], 0), ([11, 0, 1], 1), ([43, 1], 0), ([25, 1], 0), ([18, 1], 0), ([8, 0, 1], 0),
        # a set
        ([13, 4, 16, 97, 0, 1], 0), ([13, 4, 16, 97, 1, 1], 0), ([13, 5, 16, 97, 0, 1], 0), ([13, 99, 16, 97, 0, 1], 0),
        ([13, 2, 0, 1], 0), ([13, 4, 8, 17, 0, 1], 0), ([13, 4, 8, 18, 0, 1], 0),
        ([13, 5, 22, 97, 99, 0, 1], 0), ([13, 4, 22, 97, 0, 1], 0), ([13, 11, 9] + [0] * 8 + [0, 1], 0),
        ([13, 10, 9] + [0] * 7 + [0, 1], 0), ([13, 76, 10, 1] + [0] * 64 + [0] * 8 + [0, 1], 0),
        ([13, 76, 10, 1] + [1] * 64 + [0] * 8 + [0, 1], 0), ([13, 76, 10, 2**31] + [0] * 64 + [0] * 8 + [0, 1], 0),
        ([13, 76, 10, 2] + [0] * 64 + [0] * 8 + [0, 1], 0),
        # info
        ([14, 4, 0, 1, 1, 1], 0), ([14, 5, 0, 1, 1, 1], 0), ([14, 4, 8, 1, 1, 1], 0), ([14, 4, 2, 1, 1, 1], 0),
        ([14, 8, 1, 1, 1, 1, 1, 97, 0, 1], 0), ([14, 8, 1, 1, 1, 1, 1, 97, 1, 1], 0), ([14, 8, 1, 1, 1, 9, 1, 97, 0, 1], 0),
        ([14, 7, 4, 1, 1, 16, 97, 0, 1], 0), ([14, 7, 4, 1, 1, 16, 97, 5, 1], 0), ([14, 8, 5, 1, 1, 1, 1, 97, 0, 1], 0),
        # repeats
        ([24, 6, 0, 5, 16, 97, 1, 1], 0), ([24, 6, 5, 0, 16, 97, 1, 1], 0), ([24, 6, 0, 5, 16, 97, 0, 1], 0),
        ([24, 3, 0, 5, 16, 97, 1, 1], 0), ([23, 5, 0, 5, 16, 97, 18, 1], 0), ([23, 5, 0, 5, 16, 97, 1, 1], 0),
        ([28, 5, 0, 5, 16, 97, 1, 1], 0), ([28, 5, 0, 5, 16, 97, 18, 1], 0), ([29, 6, 0, 2**32 - 1, 16, 97, 1, 1], 0),
        # branches, groups and looks
        ([7, 5, 16, 97, 15, 7, 5, 16, 98, 15, 2, 0, 1], 0), ([7, 5, 16, 97, 15, 6, 5, 16, 98, 15, 2, 0, 1], 0),
        ([7, 0, 1], 0), ([7, 5, 16, 97, 16, 7, 0, 1], 0), ([27, 4, 16, 97, 1, 1], 0), ([27, 4, 16, 97, 0, 1], 0),
        ([27, 1, 16, 97, 1, 1], 0), ([4, 5, 0, 16, 97, 1, 1], 0), ([4, 5, 0, 16, 97, 0, 1], 0), ([4, 2, 0, 1], 0),
        ([12, 0, 4, 16, 97, 1], 1), ([12, 0, 4, 16, 97, 1], 0), ([12, 0, 0, 16, 97, 1], 1),
        ([12, 0, 6, 16, 97, 15, 4, 16, 98, 1], 1), ([12, 0, 6, 16, 97, 15, 9, 16, 98, 1], 1), ([15, 2, 1], 0)):
    t(comp, code, groups)

# Every real pattern passes, and hardly a part of one does.
for p in (r"a(b|c)+d", r"(a)(?(1)b|c)", r"(?<=ab)c|(?<!x)y", r"(?:(a)|b)*?\1?$", r"[^\W\d_]+é", r"(?>a+)b",
          r"(?:ab){2,5}+", r"abcab(c)", r"[Ѐ-ӿぁa]+", r"(?i:ß)k"):
    q = _parser.parse(p)
    code = list(map(int, _compiler._code(q, 0)))
    n = 0
    for i in range(len(code)):
        try:
            comp(code[:i] + [1], q.state.groups - 1)
        except RuntimeError:
            n += 1
    comp(code, q.state.groups - 1)
    print(p.encode("ascii", "backslashreplace"), len(code), n)

print("-- arguments")
for bad in (-1, 2**32, 2**64, 2**70, "a", 1.0, None, True):
    t(comp, [16, bad, 1])
for flags in (2**31, -2**31, "a", -1):
    t(comp, [1], 0, flags)
t(comp, [1], 2**70)
t(comp, [1], "a")
t(comp, (1,))
t(comp, [1], gi=None)
t(comp, [1], ig=[])
t(comp, [1], pattern=5)
t(comp, [1], pattern=memoryview(b"abcd")[::2])
t(_sre.compile, "a", 0, [1])
t(_sre.compile, pattern="a", flags=0, code=[1], groups=0, groupindex={}, indexgroup=())
t(_sre.compile, 1, 2, 3, 4, 5, 6, 7)
t(_sre.template, "a")
t(_sre.template, "a", 5)

print("-- sub")
t(re.sub, "a", 5, "a")
t(re.sub, "a", [], "a")
t(re.sub, "a", None, "b")
t(re.sub, "a", b"x", "bab")
t(re.sub, "a", b"x", "b")
t(re.sub, b"a", "x", b"bab")
t(re.sub, "a", lambda m: 5, "bab")
t(re.sub, "a", lambda m: b"x", "abab")
t(re.sub, "b", lambda m: None, "abab")
t(re.subn, b"b", lambda m: bytearray(b"-"), b"abab")
t(re.sub, b"b", bytearray(b"-"), b"abab")
t(re.sub, b"(b)", bytearray(rb"\1\1"), b"abab")
t(re.sub, "b", lambda m: 1 // 0, "abab")
t(re.subn, "x*", "-", "abxd")
t(re.subn, "", "-", "é€")
t(re.sub, "b", "\\\\", "abab", 1)
t(re.sub, r"(\w)(\d)?", r"\2\1", "a1é")
t(re.sub, "a", "b", memoryview(b"abcd"))
t(re.match, b"a", memoryview(b"abcd")[::2])


class Str(str):
    pass


print(type(re.sub("b", Str("c"), "abc")), type(re.sub("b", Str("c"), "b")), type(re.sub("z", "c", Str("b"))))
buf = bytearray(b"abab")
t(re.sub, b"b", lambda m: buf.clear(), buf)
print(buf)
buf.clear()
m = re.match("(?P<n>a)(b)?", "abc")
t(m.expand, b"n")
t(m.expand, rb"\1")
t(m.expand, 5)
t(m.expand, [])
t(m.expand, r"\g<n>\2!")
t(m.expand, "")
t(re.match(b"a(b)", b"ab").expand, "-")

print("-- sizes")
m = re.match("(a)" * 3000, "a" * 3000)
print(m.lastindex, m.span(3000), m.group(2049), len(m.groups()))
s = "é" + "ab " * 60000
print(len(re.sub("b", "cc", s)), re.subn("(b)", r"\1€", s)[1], len(re.findall("a", s)), len(re.split(" ", s)))
print({x.group() for x in re.finditer("a", s)}, re.split("b", "é€b😀bx"), re.findall(".b", "é€b😀bx"))
print(len(re.sub("b", lambda m: "xyz", "ab" * 100000)))

print("-- signals")


def ring(*a):
    raise TimeoutError("rang")


signal.signal(signal.SIGALRM, ring)
for p, x in ((r"(a+)+$", "a" * 60 + "b"), (r"(?:a|aa)+$", "a" * 90 + "b"), (r"(a*?)*?$", "a" * 60 + "b")):
    signal.setitimer(signal.ITIMER_REAL, 0.05)
    t(re.match, p, x)
    signal.setitimer(signal.ITIMER_REAL, 0)
