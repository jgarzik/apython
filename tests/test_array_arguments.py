"""array.array: what each argument may be, its iterator, and what it says of the rest."""
import array
import io


def t(n, f, *a):
    try:
        print(n, repr(f(*a))[:150])
    except Exception as e:
        print(n, type(e).__name__, str(e)[:200])


A = array.array

class L(list):
    def __iter__(s): return iter([7, 8])

class I:
    def __index__(s): return 1

class T(tuple):
    def __iter__(s): return iter([7, 8])

for v in (5, b"a", None, "ab", ""):
    t("u", A, "u", [v]); t("uapp", A("u").append, v)
    t("uset", A("u", "ab").__setitem__, 0, v); t("uins", A("u", "ab").insert, 0, v)

for c in "bBhHiIlLqQfd":
    for v in ("a", None, 1.5, 1j, 2**70, -1, -2**70, I()):
        t(c, A, c, [v]); t(c+"app", A(c).append, v); t(c+"idx", A(c, [1]).index, v)
        t(c+"cnt", A(c, [1]).count, v); t(c+"rem", A(c, [2]).remove, v)
a = A("i", [1, 2, 3])

for o in ([1], None, 5, "a", A("b")):
    t("add", lambda: a + o); t("ext", A("i", [1]).extend, o)
    def ia():
        x = A("i", [1]); x += o; return x
    t("iadd", ia); t("eq", lambda: a == o); t("lt", lambda: a < o); t("mul", lambda: a * o); t("rmul", lambda: o * a)

for i in ("a", 1.5, None, 2**70, -2**70, 5, -9, I(), slice(None, None, 0), slice("a"), (1, 2)):
    t("get", lambda: a[i]); t("del", lambda: A("i", [1, 2, 3]).__delitem__(i))
    for v in (1, A("i", [9]), A("b", [1]), [1], None): t("set", lambda: A("i", [1, 2, 3]).__setitem__(i, v))
    t("pop", A("i", [1, 2]).pop, i); t("ins", A("i", [1, 2]).insert, i, 5)
t("imul", lambda: A("i", [1]).__imul__(2**70)); t("imul", lambda: A("i", [1]).__imul__("a")); t("mul", lambda: A("i", [1]).__mul__(2**62))
print(type(iter(a)), type(iter(a)).__module__, type(iter(a)).__qualname__, type(iter(a)).__name__, repr(iter(a))[:22])
it = iter(a); next(it); t("red", it.__reduce__); t("setst", it.__setstate__, "a"); t("setst", it.__setstate__, 2**70); t("setst", it.__setstate__, -5); t("red", it.__reduce__); t("setst", it.__setstate__, 99); t("red", it.__reduce__); list(it); t("red", it.__reduce__)
t("LL", A, "i", L([1, 2])); t("TT", A, "i", T([1, 2])); t("ext", lambda: (lambda x: (x.extend(L([1, 2])), x))(A("i")))
t("fl", lambda: (lambda x: (x.fromlist(L([1, 2])), x))(A("i"))); t("fl", A("i").fromlist, (1, 2)); t("fl", A("i").fromlist, [1, "a"])

for x in (A("i"), b"abc", b"abcd", "abcd", None, 5, bytearray(b"12345678"), memoryview(b"1234")):
    t("ctor", A, "i", x); t("ctoru", A, "u", x); t("fb", lambda: (lambda y: (y.frombytes(x), y))(A("i")))
    t("fu", A("u").fromunicode, x); t("fui", A("i").fromunicode, x)
R = array._array_reconstructor

for args in ((int, "i", 1, b""), (A, "i", 8, b"1234"), (A, "i", 99, b""), (A, "z", 8, b""), (A, "i", 8, "a"), (A, "i", 8, b"123"), (5, "i", 8, b""), (A, "ii", 8, b""), (A, 5, 8, b""), (A, "u", 18, b"ab"), (A, "i", "a", b""), (bool, "i", 8, b""), (A, "f", 14, b"1234")):
    t("R", R, *args)
t("ctor", A); t("ctor", A, "ii"); t("ctor", A, 5); t("ctor", A, "z"); t("ctor", A, "i", 1, 2); t("ctor", lambda: A("i", x=5)); t("ctor", lambda: A(typecode="i"))
t("ff", a.fromfile, 5, 1); t("ff", A("i").fromfile, io.BytesIO(b"12345678"), 3); t("ff", A("i").fromfile, io.BytesIO(b"123456789"), 2); t("ff", A("i").fromfile, io.StringIO("abc"), 2); t("ff", A("i").fromfile, io.BytesIO(b""), -1); t("ff", A("i").fromfile, io.BytesIO(b""), 2**62)
t("tf", a.tofile, 5); t("bs", A("i", [1]).byteswap); t("tou", a.tounicode); t("ix", a.index, 3, -1); t("ix", a.index, 3, "a"); t("ix", a.index, 9)
t("rs", A("u", "a\ud800").tounicode); t("hash", hash, a); t("bi", a.buffer_info().__len__); t("repr", repr, A("u", "a'b")); t("repr", repr, A("d", [1.5, float("nan")]))

it = iter(a)
a2 = list(it)
a.append(4)
print(a2, list(it))


class G(A):
    def __getitem__(self, i):
        return 99


print(list(G("i", [1, 2])), [x for x in G("d", [1.5])], next(iter(G("u", "é"))))
