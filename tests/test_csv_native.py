# _csv: argument checks, the types, and a fuzz of the reader and the writer
# over dialects, quoting styles, line breaks and non-ASCII characters.
import _csv, csv, gc, io, pickle, random, weakref


def show(name, f):
    try:
        print(name, repr(f()))
    except Exception as e:
        print(name, type(e).__name__, e, "| cause", type(e.__context__).__name__)


class Attrs:
    delimiter = ";"
    quoting = csv.QUOTE_ALL


class Raises:
    @property
    def delimiter(self):
        raise RuntimeError("swallowed")


class Sub(_csv.Dialect):
    pass


sink = io.StringIO()
calls = [
    lambda: _csv.reader(), lambda: _csv.reader([], 1, 2), lambda: _csv.reader(5),
    lambda: _csv.writer(), lambda: _csv.writer(5), lambda: _csv.writer(sink, 1, 2),
    lambda: _csv.reader([], "nope"), lambda: _csv.reader([], foo=1),
    lambda: _csv.reader([], "excel", dialect="excel"),
    lambda: _csv.Dialect(1, 2, 3, 4, 5, 6, 7, 8, 9, 10),
    lambda: _csv.Dialect(foo=1), lambda: _csv.Dialect(None, ",", delimiter=","),
    lambda: type(_csv.Dialect([])), lambda: _csv.Reader(), lambda: _csv.Writer(1),
    lambda: _csv.register_dialect(), lambda: _csv.register_dialect(1),
    lambda: _csv.register_dialect("a", "b", "c"), lambda: _csv.register_dialect("a", quoting=9),
    lambda: _csv.unregister_dialect("nope"), lambda: _csv.unregister_dialect([]),
    lambda: _csv.unregister_dialect(), lambda: _csv.get_dialect("nope"),
    lambda: _csv.get_dialect([]), lambda: _csv.get_dialect(name="nope"),
    lambda: _csv.list_dialects(1), lambda: _csv.field_size_limit("x"),
    lambda: _csv.field_size_limit(True), lambda: _csv.field_size_limit(1 << 80),
    lambda: _csv.field_size_limit(1, 2), lambda: _csv.field_size_limit(new_limit=131072),
    lambda: _csv.field_size_limit(), lambda: _csv.Dialect(Raises()).delimiter,
    lambda: _csv.Dialect(Attrs).delimiter, lambda: _csv.Dialect(Attrs, quoting=0).quoting,
    lambda: next(_csv.reader([b"x"])), lambda: next(_csv.reader([5])),
    lambda: _csv.writer(sink).writerow(5), lambda: _csv.writer(sink).writerows(5),
    lambda: _csv.writer(sink).writerows([5]), lambda: _csv.writer(sink).writerow(),
]
for i, f in enumerate(calls):
    show(i, f)
for name in ("delimiter", "quotechar", "escapechar", "lineterminator", "quoting",
             "doublequote", "skipinitialspace", "strict"):
    for value in (None, "", "x", "xy", "\u20ac", 1, 2.5, b"x", [], "\n", " ", 7, True, 1 << 40):
        show((name, value), lambda: [getattr(_csv.Dialect(**{name: value}), n) for n in
             ("delimiter", "quotechar", "escapechar", "lineterminator", "quoting",
              "doublequote", "skipinitialspace", "strict")])

d = _csv.Dialect()
r = _csv.reader(["a,b", "c"])
w = _csv.writer(sink)
for obj, name in ((d, "delimiter"), (d, "strict"), (d, "quoting"), (d, "zzz"), (r, "dialect"),
                  (r, "line_num"), (r, "zzz"), (w, "dialect")):
    show(("set", name), lambda: setattr(obj, name, 1))
    show(("del", name), lambda: delattr(obj, name))
for tp in (_csv.Dialect, _csv.Reader, _csv.Writer, _csv.Error):
    print(tp, tp.__name__, tp.__module__, tp.__mro__, sorted(tp.__dict__), tp.__doc__)
for name in ("delimiter", "strict", "quoting"):
    print(_csv.Dialect.__dict__[name])
print(_csv.Reader.__dict__["line_num"], _csv.Writer.__dict__["dialect"])
for proto in range(6):
    show(proto, lambda: pickle.dumps(d, proto))
show("setattr on type", lambda: setattr(_csv.Dialect, "x", 1))
print(_csv.Dialect(d) is d, type(_csv.Dialect(d, strict=1)), type(Sub("excel")), type(Sub(d)), Sub(delimiter="|").delimiter)
print(r.line_num, next(r), r.line_num, list(r), r.line_num, next(r, "end"), iter(r) is r, r.dialect.delimiter)
print(sorted(n for n in dir(_csv) if n != "__file__"), _csv.__version__, _csv._dialects.keys(), _csv.__doc__[:40])


def cycles():
    class L(list):
        pass
    for make in (lambda x: _csv.reader(x), lambda x: _csv.writer(x)):
        src = L()
        src.write = print
        src.me = make(src)
        ref = weakref.ref(src)
        del src
        gc.collect()
        yield ref()


print(list(cycles()))
print(_csv.reader, _csv.reader.__module__, _csv.writer.__qualname__, _csv.field_size_limit.__name__)


class SubReader(_csv.Reader):
    pass


show("subclass of reader", SubReader)


old = csv.field_size_limit(5)
for text in ("12345", "123456", "\u20ac" * 5, "\u20ac" * 6, '"123\n45"', '"123\n456"', "1,123456", "a" * 5 + "," + "b" * 5):
    show(("limit", text), lambda: list(csv.reader(text.splitlines(True))))
csv.field_size_limit(old)


class Num:
    def __init__(self, n): self.n = n
    def __str__(self): return "num,%d" % self.n
    def __float__(self): return 1.0


class BadStr:
    def __str__(self): raise ZeroDivisionError("str")


class NotStr:
    def __str__(self): return 5


class S(str):
    pass


show("badstr", lambda: csv.writer(sink).writerow([BadStr()]))
show("notstr", lambda: csv.writer(sink).writerow([NotStr()]))
show("gen", lambda: csv.writer(sink).writerow(1 / 0 for _ in "a"))


class Ret:
    def write(self, s): return [s]


show("returns", lambda: csv.writer(Ret()).writerow([S("x,"), 1, 2.5, None, True, 1j]))

rnd = random.Random(12345)
CHARS = 'ab 1.5,;"\'\\\n\r\t\u00e9\u20ac\U0001f600\0'
digest = []


def rand_dialect():
    kw = {}
    if rnd.random() < .5: kw["delimiter"] = rnd.choice(',; \t\u00e9a\u20ac"')
    if rnd.random() < .4: kw["quotechar"] = rnd.choice(['"', "'", None, "\u20ac", "b"])
    if rnd.random() < .4: kw["escapechar"] = rnd.choice(["\\", None, "'", "\U0001f600", "a"])
    if rnd.random() < .4: kw["lineterminator"] = rnd.choice(["\n", "\r\n", "", "ab", "\u20ac!", "1"])
    if rnd.random() < .7: kw["quoting"] = rnd.randrange(6)
    if kw.get("quoting") == csv.QUOTE_NONNUMERIC:
        kw.pop("escapechar", None)      # 3.12 changed what such a field reads as
    for flag in ("doublequote", "skipinitialspace", "strict"):
        if rnd.random() < .4: kw[flag] = rnd.random() < .5
    return kw


def outcome(f):
    try:
        return f()
    except (csv.Error, TypeError, ValueError) as e:
        return type(e).__name__ + ": " + str(e)


def word():
    return "".join(rnd.choice(CHARS) for _ in range(rnd.choice((0, 1, 2, 5, 12))))


VALUES = [None, 1, -7, 2.5, 1e100, True, 1j, Num(3), S("s"), S("a,b"), [1, 2], b"z"]
for i in range(4000):
    kw = rand_dialect()
    lines = [word() + rnd.choice(("", "\n", "\r\n", "\r")) for _ in range(rnd.randrange(1, 5))]

    def read():
        rd, out = csv.reader(lines, **kw), []
        while True:
            row = outcome(lambda: next(rd, "END"))
            out.append((row, rd.line_num))
            if row == "END" or len(out) > 9:
                return out

    def write():
        out = io.StringIO(newline="")
        wr = csv.writer(out, **kw)
        res = [outcome(lambda: wr.writerow([rnd.choice(VALUES) if rnd.random() < .3 else word()
                                            for _ in range(rnd.randrange(4))])) for _ in range(3)]
        return res, out.getvalue()

    a, b = outcome(read), outcome(write)
    digest.append(ascii((a, b)))
    if i % 100 == 0:
        print(i, ascii(kw), ascii(a), ascii(b))
import hashlib
for i in range(0, 4000, 250):
    print(i, hashlib.sha256("\n".join(digest[i:i + 250]).encode()).hexdigest()[:16])


class SubWriter(_csv.Writer):
    pass


class SubError(_csv.Error):
    pass


show("subclass of writer", SubWriter)
try:
    weakref.ref(_csv.Error())
except TypeError:
    print("no weakref to Error")
show("weakref to a subclass", lambda: type(weakref.ref(SubError())))
