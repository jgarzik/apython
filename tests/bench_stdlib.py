"""bench_stdlib.py - the standard library under load, timed in-process.

The other harnesses measure the interpreter: loops, calls, containers,
numbers.  A real program spends much of its time in the standard library
instead, and that code runs either as Python bytecode or as a native module.
Measuring it is what finds a pure-Python stand-in that is 50x slower than
CPython's C module.

Each case is a function that does its setup (imports, data, files) untimed
and returns a zero-argument `run`.  `run` does the work and returns a value
whose repr is the same on both interpreters: a checksum, a count, a
`zlib.crc32` of the bytes produced.  The driver prints that repr first, so
tests/run_stdlib_bench.sh diffs the two interpreters before it trusts a time.
A native module that computes the wrong answer is usually faster.

    <interpreter> bench_stdlib.py --list
    <interpreter> bench_stdlib.py CASE      # prints repr(result), then best ms

Timing is best of five calls of `run`, so setup, imports, and interpreter
startup are excluded.  Every loop is inside a function, for the reason the
other harnesses record: at module scope it would measure LOAD_NAME.
"""

import os
import sys
import time

CASES = {}


def case(fn):
    CASES[fn.__name__] = fn
    return fn


def _tmpdir():
    import tempfile
    return tempfile.mkdtemp(prefix="apy-stdbench-")


# ---- text and binary I/O ---------------------------------------------------

@case
def io_readline():
    import shutil
    d = _tmpdir()
    p = os.path.join(d, "t.txt")
    with open(p, "w") as f:
        f.write("line of text here 12345\n" * 100000)

    def run():
        n = 0
        with open(p) as f:
            for line in f:
                n += len(line)
        return n
    run.cleanup = lambda: shutil.rmtree(d)
    return run


@case
def io_write_text():
    import shutil
    d = _tmpdir()
    p = os.path.join(d, "t.txt")

    def run():
        with open(p, "w") as f:
            for i in range(200000):
                f.write("line %d\n" % i)
        return os.path.getsize(p)
    run.cleanup = lambda: shutil.rmtree(d)
    return run


@case
def io_read_bytes():
    import shutil
    d = _tmpdir()
    p = os.path.join(d, "b.bin")
    with open(p, "wb") as f:
        f.write(b"x" * (1 << 20))

    def run():
        n = 0
        for _ in range(100):
            with open(p, "rb") as f:
                while True:
                    b = f.read(4096)
                    if not b:
                        break
                    n += len(b)
        return n
    run.cleanup = lambda: shutil.rmtree(d)
    return run


@case
def io_stringio():
    import io

    def run():
        n = 0
        for _ in range(300):
            b = io.StringIO()
            for i in range(1000):
                b.write("abc")
            n += len(b.getvalue())
        s = io.StringIO("a line\n" * 20000)
        for line in s:
            n += 1
        return n
    return run


@case
def io_bytesio():
    import io

    def run():
        n = 0
        for _ in range(300):
            b = io.BytesIO()
            for i in range(1000):
                b.write(b"abc")
            n += len(b.getvalue())
        return n
    return run


@case
def print_file():
    f = open(os.devnull, "w")

    def run():
        for i in range(200000):
            print(i, "x", file=f)
        return 0
    run.cleanup = f.close
    return run


# ---- serialization ---------------------------------------------------------

def _pickle_data():
    return [{"k%d" % i: (i, str(i), 1.5, None, [i, i + 1])} for i in range(50)]


def _pickle_exchange(mode, path):
    import pickle
    obj = _pickle_data()
    if mode == "--write-pickle":
        with open(path, "wb") as f:
            f.write(pickle.dumps(obj))
    else:
        with open(path, "rb") as f:
            if pickle.loads(f.read()) != obj:
                raise ValueError("pickle decoded to a different value")


@case
def pickle_roundtrip():
    import pickle
    import zlib
    obj = _pickle_data()

    def run():
        crc = 0
        for _ in range(3000):
            b = pickle.dumps(obj)
            crc = zlib.crc32(b, crc)
            pickle.loads(b)
        return crc
    return run


# Same workload as pickle_roundtrip. Keep the opposite operation and
# checksums out of the hot loop so we can attribute the cost.
@case
def pickle_encode():
    import pickle
    obj = _pickle_data()

    def run():
        for _ in range(3000):
            data = pickle.dumps(obj)
        return data
    return run


@case
def pickle_decode():
    import pickle
    data = pickle.dumps(_pickle_data())

    def run():
        for _ in range(3000):
            obj = pickle.loads(data)
        return obj
    return run


@case
def struct_pack():
    import struct
    s = struct.Struct("<iqd")

    def run():
        t = 0
        for i in range(300000):
            t += s.unpack(s.pack(i, i, 1.0))[0]
        t += len(struct.pack(">HHI", 1, 2, 3)) * struct.calcsize("<5s")
        return t
    return run


@case
def json_dumps():
    import json
    obj = {"k%d" % i: [i, 1.5, "sé", None, True] for i in range(50)}

    def run():
        n = 0
        for _ in range(3000):
            n += len(json.dumps(obj))
        return n
    return run


@case
def json_loads():
    import json
    s = json.dumps({"k%d" % i: [i, 1.5, "sé", None, True]
                    for i in range(50)})

    def run():
        n = 0
        for _ in range(3000):
            n += len(json.loads(s))
        return n
    return run


@case
def csv_reader():
    import csv
    import io
    s = "a,b,c,\"d,e\",1.5\n" * 1000

    def run():
        n = 0
        for _ in range(50):
            for row in csv.reader(io.StringIO(s)):
                n += len(row)
        return n
    return run


@case
def csv_writer():
    import csv
    import io
    rows = [("a", 1, 2.5, "x,y", None)] * 1000

    def run():
        n = 0
        for _ in range(50):
            b = io.StringIO()
            csv.writer(b).writerows(rows)
            n += len(b.getvalue())
        return n
    return run


@case
def base64_codec():
    import base64
    b = bytes(range(256)) * 4

    def run():
        n = 0
        for _ in range(30000):
            n += len(base64.b64decode(base64.b64encode(b)))
        return n
    return run


@case
def binascii_hex_crc():
    import binascii
    b = bytes(range(256)) * 4

    def run():
        n = 0
        for _ in range(50000):
            n += len(binascii.hexlify(b))
            n ^= binascii.crc32(b)
        return n
    return run


@case
def zlib_roundtrip():
    import zlib
    b = b"hello world " * 1000

    def run():
        n = 0
        for _ in range(2000):
            n += len(zlib.decompress(zlib.compress(b)))
        return n
    return run


@case
def copy_deepcopy():
    import copy
    obj = [{"a": [1, 2, (3, 4)], "b": "x", "c": {1, 2}} for _ in range(50)]

    def run():
        n = 0
        for _ in range(1000):
            n += len(copy.deepcopy(obj))
        return n
    return run


# ---- numbers and dates ------------------------------------------------------

@case
def decimal_arith():
    from decimal import Decimal

    def run():
        a = Decimal("1.1")
        s = Decimal(0)
        for i in range(100000):
            s += a * i
        return str(s)
    return run


@case
def decimal_quantize():
    from decimal import Decimal, ROUND_HALF_EVEN
    vals = [Decimal(i) / 7 for i in range(1, 1001)]
    q = Decimal("0.01")

    def run():
        s = Decimal(0)
        for _ in range(50):
            for v in vals:
                s += v.quantize(q, rounding=ROUND_HALF_EVEN)
        return str(s)
    return run


@case
def datetime_arith():
    import datetime

    def run():
        d = datetime.datetime(2020, 1, 1)
        td = datetime.timedelta(seconds=37)
        for _ in range(100000):
            d = d + td
        return d.isoformat()
    return run


@case
def datetime_format():
    import datetime
    d = datetime.datetime(2020, 5, 17, 13, 45, 12, 123456)

    def run():
        n = 0
        for i in range(50000):
            n += len(d.isoformat())
            n += len(d.strftime("%Y-%m-%d %H:%M:%S"))
            n += datetime.date.fromisoformat("2020-05-17").day
        return n
    return run


@case
def fractions_sum():
    from fractions import Fraction

    def run():
        s = Fraction(0)
        for i in range(1, 20000):
            s += Fraction(1, i % 97 + 1)
        return str(s)
    return run


@case
def statistics_stdev():
    import statistics
    data = [float(i) for i in range(10000)]

    def run():
        t = 0.0
        for _ in range(20):
            t += statistics.mean(data) + statistics.stdev(data)
        return "%.6f" % t
    return run


@case
def math_funcs():
    import math

    def run():
        t = 0.0
        for i in range(300000):
            t += math.sqrt(i) + math.floor(i * 0.5)
        return "%.3f" % t
    return run


@case
def random_draws():
    import random

    def run():
        r = random.Random(42)
        t = 0
        for _ in range(300000):
            t += r.random() > 0.5
        for _ in range(100000):
            t += r.randrange(1000)
            t += ord(r.choice("abcdef"))
        return t
    return run


# ---- containers and functional tools ----------------------------------------

@case
def deque_ops():
    from collections import deque

    def run():
        d = deque()
        for i in range(300000):
            d.append(i)
        t = 0
        while d:
            t += d.popleft()
        b = deque(maxlen=100)
        for i in range(200000):
            b.append(i)
        return t + sum(b)
    return run


@case
def ordereddict_ops():
    from collections import OrderedDict

    def run():
        t = 0
        for _ in range(300):
            o = OrderedDict()
            for i in range(1000):
                o[i] = i
            o.move_to_end(5)
            t += o.popitem()[0]
            t += len(o)
        return t
    return run


@case
def counter_defaultdict():
    from collections import Counter, defaultdict

    def run():
        c = Counter()
        dd = defaultdict(list)
        for i in range(300000):
            c[i % 100] += 1
            dd[i % 50].append(i)
        return len(c) + len(dd) + c.most_common(1)[0][1]
    return run


@case
def namedtuple_access():
    from collections import namedtuple
    P = namedtuple("P", "x y")

    def run():
        t = 0
        for i in range(300000):
            t += P(i, i).x
        return t
    return run


@case
def heapq_ops():
    import heapq

    def run():
        t = 0
        for _ in range(30):
            h = []
            for i in range(10000):
                heapq.heappush(h, (i * 7919) % 10007)
            while h:
                t += heapq.heappop(h)
        return t
    return run


@case
def bisect_search():
    import bisect
    data = list(range(10000))

    def run():
        t = 0
        for i in range(300000):
            t += bisect.bisect_left(data, i % 10000)
        return t
    return run


@case
def itertools_combinatorics():
    import itertools

    def run():
        t = 0
        for _ in range(300):
            t += len(list(itertools.permutations(range(6))))
            t += len(list(itertools.combinations(range(12), 3)))
            t += sum(itertools.islice(itertools.chain(range(500),
                                                      range(500)), 1000))
            t += len(list(itertools.product(range(10), repeat=2)))
        return t
    return run


@case
def operator_getters():
    import operator
    g = operator.itemgetter(1)
    a = operator.attrgetter("real")
    pairs = [(i, -i) for i in range(1000)]

    def run():
        t = 0
        for i in range(300000):
            t += a(i) + operator.add(i, 1)
        for _ in range(100):
            t += sorted(pairs, key=g)[0][0]
        return t
    return run


@case
def functools_partial():
    import functools
    f = functools.partial(max, 0)

    def run():
        t = 0
        for i in range(300000):
            t += f(i)
        return t
    return run


@case
def functools_lru_cache():
    import functools

    @functools.lru_cache(None)
    def f(x):
        return x

    def run():
        t = 0
        for i in range(300000):
            t += f(i & 255)
        return t
    return run


@case
def weakref_create():
    import weakref

    class A:
        pass

    def run():
        t = 0
        keep = A()
        for _ in range(300000):
            t += weakref.ref(keep)() is keep
            weakref.ref(A())
        return t
    return run


@case
def contextvars_ops():
    import contextvars
    v = contextvars.ContextVar("v")

    def run():
        t = 0
        for i in range(300000):
            v.set(i)
            t += v.get()
        return t
    return run


# ---- text processing --------------------------------------------------------

@case
def re_search():
    import re
    p = re.compile(r"(\d+)-(\d+)")
    s = "abc 123-456 def" * 3

    def run():
        t = 0
        for _ in range(100000):
            t += len(p.search(s).group(1))
        return t
    return run


@case
def re_sub():
    import re
    s = "a  b   c    d " * 4

    def run():
        t = 0
        for _ in range(30000):
            t += len(re.sub(r"\s+", " ", s))
        return t
    return run


@case
def re_findall():
    import re
    p = re.compile(r"(\w+)@(\w+)\.com")
    s = "foo bar baz qux@example.com zzz " * 5

    def run():
        t = 0
        for _ in range(50000):
            t += len(p.findall(s))
        return t
    return run


@case
def str_format_method():
    def run():
        t = 0
        for i in range(300000):
            t += len("{} {:>5} {:.2f}".format(i, "a", 1.5))
        return t
    return run


@case
def textwrap_wrap():
    import textwrap
    text = "word " * 2000

    def run():
        t = 0
        for _ in range(30):
            t += len(textwrap.wrap(text, 70))
        return t
    return run


@case
def unicodedata_normalize():
    import unicodedata
    s = "héllo wörld ﬁ" * 100

    def run():
        t = 0
        for _ in range(500):
            t += len(unicodedata.normalize("NFKD", s))
            t += len(unicodedata.normalize("NFC", s))
        return t
    return run


@case
def string_template():
    import string
    tmpl = string.Template("$who likes $what, ${n} times")

    def run():
        t = 0
        for i in range(100000):
            t += len(tmpl.substitute(who="tim", what="kung pao", n=i))
        return t
    return run


@case
def urllib_parse():
    from urllib.parse import urlsplit, quote, unquote, urlencode

    def run():
        t = 0
        for i in range(30000):
            u = urlsplit("https://user@example.com:8080/a/b?x=%d&y=2#f" % i)
            t += len(u.netloc) + (u.port or 0)
            t += len(unquote(quote("a b/cé?%d" % i)))
            t += len(urlencode({"a": i, "b": "x y"}))
        return t
    return run


@case
def hashlib_small():
    import hashlib

    def run():
        t = 0
        for _ in range(200000):
            t += hashlib.md5(b"abc").digest()[0]
        return t
    return run


@case
def hashlib_large():
    import hashlib
    b = b"x" * (1 << 20)

    def run():
        return hashlib.sha256(b * 50).hexdigest()
    return run


# ---- object model helpers ---------------------------------------------------

@case
def enum_access():
    import enum

    class C(enum.Enum):
        A = 1
        B = 2

    def run():
        t = 0
        for _ in range(300000):
            t += C.A.value + C(2).value
        return t
    return run


@case
def dataclass_eq():
    import dataclasses

    @dataclasses.dataclass
    class D:
        x: int
        y: int

    def run():
        t = 0
        for i in range(300000):
            t += D(i, i) == D(i, i)
        return t
    return run


@case
def abc_isinstance():
    from collections.abc import Mapping, Sequence
    objs = [{}, [], (), "s", 1, set()]

    def run():
        t = 0
        for _ in range(50000):
            for o in objs:
                t += isinstance(o, Mapping) + isinstance(o, Sequence)
        return t
    return run


@case
def gc_many_instances():
    class P:
        def __init__(self, a, b):
            self.a = a
            self.b = b

    def run():
        objs = [P(i, i) for i in range(500000)]
        return len(objs)
    return run


# ---- system and concurrency -------------------------------------------------

@case
def logging_info():
    import logging
    f = open(os.devnull, "w")
    lg = logging.getLogger("apy-stdbench")
    lg.addHandler(logging.StreamHandler(f))
    lg.setLevel(logging.INFO)
    lg.propagate = False

    def run():
        for i in range(30000):
            lg.info("msg %d", i)
        return 0
    run.cleanup = f.close
    return run


@case
def threading_lock():
    import threading
    lk = threading.Lock()

    def run():
        t = 0
        for _ in range(300000):
            with lk:
                t += 1
        return t
    return run


@case
def sqlite3_query():
    import sqlite3
    c = sqlite3.connect(":memory:")
    c.execute("create table t(a, b)")
    c.executemany("insert into t values(?, ?)",
                  ((i, str(i)) for i in range(100000)))

    def run():
        t = 0
        for _ in range(5):
            t += len(c.execute("select * from t").fetchall())
        return t
    run.cleanup = c.close
    return run


@case
def asyncio_await():
    import asyncio

    async def f():
        return 1

    async def main():
        t = 0
        for _ in range(50000):
            t += await f()
        await asyncio.gather(*(asyncio.sleep(0) for _ in range(5000)))
        return t

    def run():
        return asyncio.run(main())
    return run


@case
def subprocess_run():
    import subprocess

    def run():
        t = 0
        for _ in range(30):
            t += subprocess.run(["true"]).returncode
        return t
    return run


@case
def os_walk_stat():
    import shutil
    d = _tmpdir()
    for i in range(20):
        sub = os.path.join(d, "d%d" % i)
        os.mkdir(sub)
        for j in range(50):
            open(os.path.join(sub, "f%d" % j), "w").close()

    def run():
        t = 0
        for _ in range(10):
            for root, dirs, files in os.walk(d):
                for name in files:
                    t += os.stat(os.path.join(root, name)).st_size + 1
        return t
    run.cleanup = lambda: shutil.rmtree(d)
    return run


@case
def pathlib_ops():
    from pathlib import PurePosixPath

    def run():
        t = 0
        for i in range(30000):
            p = PurePosixPath("/usr/lib") / ("x%d" % i) / "file.tar.gz"
            t += len(p.suffixes) + len(p.parts) + len(p.stem)
        return t
    return run


# ---- the compiler -----------------------------------------------------------

_SOURCE_UNIT = '''
class Point{n}:
    """A docstring with "quotes" and an escape \\n."""
    __slots__ = ("x", "y")

    def __init__(self, x: int = 0, y: float = 1.5e-3) -> None:
        self.x, self.y = x, y

    async def fetch(self, *args, **kw):
        async with kw.get("lock") as lk:
            return [a ** 2 for a in args if a % 3 != 0], {{k: v for k, v in kw.items()}}

    def describe(self):
        match self.x:
            case 0 | 1:
                s = f"small {{self.x!r:>4}} and {{self.y:.2f}}"
            case int(v) if v > 100:
                s = rb"big\\d" + b"\\x00"
            case _:
                s = (lambda q=0x1F, r=0o17, t=0b101: q | r & t)()
        try:
            return s @ self if False else s
        except (ValueError, KeyError) as e:
            raise RuntimeError("bad") from e
        finally:
            del s
'''


def _source():
    # Generated, not read from the library: the two interpreters ship
    # different patch releases of the standard library, and a case must give
    # both the same input.
    return "".join(_SOURCE_UNIT.format(n=n) for n in range(150))


@case
def tokenize_module():
    import io
    import tokenize
    src = _source()

    def run():
        t = 0
        for _ in range(3):
            t += sum(1 for _ in tokenize.generate_tokens(
                io.StringIO(src).readline))
        return t
    return run


@case
def compile_module():
    src = _source()

    def run():
        t = 0
        for _ in range(20):
            t += len(compile(src, "x", "exec").co_names)
        return t
    return run


@case
def ast_parse():
    import ast
    src = _source()

    def run():
        t = 0
        for _ in range(10):
            t += len(ast.parse(src).body)
        return t
    return run


def main(argv):
    if argv == ["--list"]:
        print(" ".join(CASES))
        return 0
    if len(argv) == 2 and argv[0] in ("--write-pickle", "--check-pickle"):
        _pickle_exchange(*argv)
        return 0
    if len(argv) != 1 or argv[0] not in CASES:
        print("usage: bench_stdlib.py --list | CASE", file=sys.stderr)
        return 2
    run = CASES[argv[0]]()
    best = None
    try:
        for _ in range(5):
            s = time.perf_counter()
            result = run()
            e = time.perf_counter() - s
            if best is None or e < best:
                best = e
    finally:
        cleanup = getattr(run, "cleanup", None)
        if cleanup is not None:
            cleanup()
    print(repr(result))
    print("%.3f" % (best * 1000.0))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
