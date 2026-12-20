# marshal: how deeply objects may nest, what a file's methods may answer, and
# what dump() and dumps() take and give back.
import io
import marshal


def t(name, f, *a):
    try:
        r = f(*a)
    except Exception as e:
        r = "%s: %s" % (type(e).__name__, e)
    print(name, r)


def kind(v):
    return type(v).__name__


def nested(n):
    return b")\1" * n + b"N"


for n in (1, 1998, 1999, 2000, 2001, 5000, 200000):
    t("loads %d" % n, lambda: kind(marshal.loads(nested(n))))
    t("load %d" % n, lambda: kind(marshal.load(io.BytesIO(nested(n)))))

for n in (1999, 2000, 2500):
    v = None
    for _ in range(n):
        v = [v]
    t("dumps %d" % n, lambda: len(marshal.dumps(v)))
    t("dump %d" % n, lambda: marshal.dump(v, io.BytesIO()) > 0)
loop = []
loop.append(loop)
t("loop", marshal.dumps, loop, 2)


class File(io.BytesIO):
    answer = b""

    def read(self, n=-1):
        return self.answer


for v in ("", None, 5, bytearray(), b"", memoryview(b"")):
    f = File(b"N")
    f.answer = v
    t("read -> " + kind(v), marshal.load, f)


class Into:
    def __init__(self, f):
        self.f = f

    def read(self, n):
        return b""

    def readinto(self, b):
        return self.f(b)


t("too much", marshal.load, Into(lambda b: 5))
t("nothing", marshal.load, Into(lambda b: 0))
t("negative", marshal.load, Into(lambda b: -1))
t("a str", marshal.load, Into(lambda b: "a"))
t("given a", marshal.load, Into(lambda b: print(kind(b), len(b), b.readonly) or 0))


def shorten(b):
    owner = b.obj
    b.release()
    if owner is not None:
        owner.clear()
    return 1


try:
    marshal.load(Into(shorten))         # no more than what is left is read
except (EOFError, ValueError):
    pass
t("raises", marshal.load, Into(lambda b: 1 / 0))


class OnlyRead:
    def read(self, n):
        return b"N"[:n]


t("no readinto", marshal.load, OnlyRead())
t("no read", marshal.load, object())


# A load whose readinto loads.
def inner(b):
    b[:] = b"N"
    assert marshal.loads(nested(1500)) is not None
    return 1


t("load in a load", marshal.load, Into(inner))

for v in ("a", None, 5, bytearray(b"N"), memoryview(b"N.N.")[::2], memoryview(b"NN")):
    t("loads " + kind(v), marshal.loads, v)


class Out:
    def write(self, b):
        self.got = b
        return ["what", "write", "answered"]


o = Out()
t("dump", marshal.dump, 5, o)
print(o.got)
t("dump no write", marshal.dump, 5, object())
t("dump bad first", marshal.dump, object(), object())


class I:
    def __init__(self, v):
        self.v = v

    def __index__(self):
        return self.v


for v in (I(2), 2**31, -2**31, 2**70, 1.5, "a"):
    t("version", marshal.dumps, 5, v)
    t("dump version", marshal.dump, 5, io.BytesIO(), v)

released = memoryview(b"abc")
released.release()
for v in (released, memoryview(b"abcd")[::2], memoryview(bytearray(b"xy")), bytearray(b"z"), object()):
    t("dumps " + kind(v), marshal.dumps, v, 2)
