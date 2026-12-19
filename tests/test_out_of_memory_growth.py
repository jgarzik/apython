"""Growing anything until there is no more memory raises MemoryError."""
import io
import resource
from array import array
from collections import deque

M = 1 << 20
# What there is to grow into: more than is in use or reserved now.
with open("/proc/self/statm") as f:
    LIMIT = int(f.read().split()[0]) * resource.getpagesize() + 400 * M
resource.setrlimit(resource.RLIMIT_AS, (LIMIT, LIMIT))


def grow(name, f, *args):
    try:
        f(*args)
    except MemoryError:
        print("grow", name, "MemoryError")


def double(x):
    while True:
        x = x + x


def extend(x, more):
    while True:
        x += more


def fill(add):
    i = 0
    while True:
        add(i)
        i += 1


grow("str", double, "ab" * 1000)
grow("bytes", double, b"ab" * 1000)
grow("list", double, [0] * 1000)
grow("tuple", double, (0,) * 1000)
grow("str in place", extend, "ab", "ab" * M)
grow("list in place", extend, [], [0] * M)
grow("bytearray extend", fill, lambda i, b=bytearray(): b.extend(b"ab" * M))
grow("append", fill, [].append)
grow("deque", fill, deque([0] * (4 * M)).append)
grow("set", fill, set().add)
grow("set(range)", set, range(1 << 40))
grow("dict", dict.fromkeys, range(1 << 40))
grow("setdefault", fill, {}.setdefault)
grow("join", "ab".join, ["c" * M] * 2000)
grow("bytes join", b"ab".join, [b"c" * M] * 2000)
grow("replace", ("a" * M).replace, "a", "b" * 2000)
grow("replace empty", ("a" * M).replace, "", "b" * 2000)
grow("bytes replace", (b"a" * M).replace, b"a", b"b" * 2000)
grow("split", ("a " * (60 * M)).split)
grow("split at", ("a," * (60 * M)).split, ",")
grow("rsplit", ("a " * (60 * M)).rsplit)
grow("splitlines", ("a\n" * (60 * M)).splitlines)
grow("memoryview.tolist", memoryview(b"a" * (50 * M)).tolist)
grow("array.tolist", array("b", b"a" * (50 * M)).tolist)
grow("list repr", repr, ["a" * M] * 2000)
grow("tuple repr", repr, ("a" * M,) * 2000)
grow("dict repr", repr, dict.fromkeys(range(2000), "a" * M))
grow("bytes repr", repr, b"\0" * (110 * M))
grow("BytesIO", lambda: fill(lambda i, b=io.BytesIO(): b.write(b"a" * M)))
grow("StringIO", lambda: fill(lambda i, b=io.StringIO(): b.write("a" * M)))
with open("/dev/zero", "rb") as f:
    grow("read all", f.read)
with open("/dev/zero") as f:
    grow("read text", f.read)
s = set(range(M))
grow("set copies", lambda: [s.copy() for _ in range(100)])
grow("set unions", lambda: [s | {-1} for _ in range(100)])
del s
print(sum([1, 2, 3]), "still here")
