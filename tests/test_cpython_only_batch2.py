# Regression tests for behavioral bugs uncovered by auditing @cpython_only tests (batch 2).
import collections
import pickle
import _random
import subprocess
import sys
import unicodedata
import zlib

# 1. str.expandtabs / str.replace / % / str.format exact-str identity
s = "abc"
print("OK expandtabs id", s.expandtabs() is s)
text = "abc def"
print("OK replace id", text.replace("abc", "abc") is text)
print("OK replace nomatch id", text.replace("zzz", "yyy") is text)
print("OK replace count0 id", text.replace("abc", "xyz", 0) is text)

class SubStr(str):
    pass
sub = SubStr("abc")
print("OK substr expandtabs", type(sub.expandtabs()) is str)
print("OK substr replace", type(sub.replace("z", "y")) is str)

t = "abcde"
print("OK mod %s", ("%s" % t) is t)
print("OK mod %.5s", ("%.5s" % t) is t)
print("OK mod %.10s", ("%.10s" % t) is t)
print("OK mod %1s", ("%1s" % t) is t)
print("OK mod %5s", ("%5s" % t) is t)
print("OK mod empty", (t % ()) is t)
print("OK fmt {0}", "{0}".format(t) is t)
print("OK fmt {0:s}", "{0:s}".format(t) is t)
print("OK fmt {0:.5s}", "{0:.5s}".format(t) is t)
print("OK fmt {0:.10s}", "{0:.10s}".format(t) is t)
print("OK fmt {0:1s}", "{0:1s}".format(t) is t)
print("OK fmt {0:5s}", "{0:5s}".format(t) is t)
print("OK fmt empty", t.format() is t)
print("OK substr fmt arg", type("{0}".format(sub)) is str)
print("OK substr mod arg", type("%s" % sub) is str)

# 2. deque subclass whose __new__ returns non-deque (bpo-31608)
class BadDeque(collections.deque):
    pass
d = BadDeque()
BadDeque.__new__ = lambda cls, *a, **kw: [42]
for op in (lambda: d * 42, lambda: d + collections.deque([1, 2, 3])):
    try:
        op()
        print("FAIL deque bad new")
    except TypeError:
        print("OK deque bad new")

# 3. _random.Random is not directly picklable (bpo-41052)
r = _random.Random()
for proto in range(pickle.HIGHEST_PROTOCOL + 1):
    try:
        pickle.dumps(r, proto)
        print("FAIL _random pickle", proto)
    except TypeError:
        pass
print("OK _random unpicklable")

# 4. seqiter overflow at sys.maxsize (issue 22939)
class UnlimitedSeq:
    def __getitem__(self, i):
        return i
it = iter(UnlimitedSeq())
it.__setstate__(sys.maxsize - 2)
print("OK seqiter max-2", next(it) == sys.maxsize - 2)
print("OK seqiter max-1", next(it) == sys.maxsize - 1)
for _ in range(2):
    try:
        next(it)
        print("FAIL seqiter overflow")
    except OverflowError:
        print("OK seqiter overflow")

# 5. zlib.Compress / zlib.Decompress disallow instantiation
for tp in (type(zlib.compressobj()), type(zlib.decompressobj())):
    try:
        tp()
        print("FAIL zlib inst", tp.__name__)
    except TypeError as e:
        print("OK zlib inst", "cannot create" in str(e))

# 6. unicodedata.UCD exposed, disallows instantiation, and methods bind cleanly
print("OK ucd type", type(unicodedata.ucd_3_2_0) is unicodedata.UCD)
print("OK ucd methods", unicodedata.ucd_3_2_0.category("\u0221"), unicodedata.ucd_3_2_0.lookup("SPACE"))
try:
    unicodedata.UCD()
    print("FAIL ucd inst")
except TypeError as e:
    print("OK ucd inst", "cannot create 'unicodedata.UCD' instances" in str(e))

# 7. CLI: --help-env, --help-all, unknown short/long option, -X frozen_modules=
p = subprocess.run([sys.executable, "--help-env"], capture_output=True)
print("OK help-env", p.returncode == 0 and b"PYTHONHOME" in p.stdout)
p = subprocess.run([sys.executable, "--help-all"], capture_output=True)
print("OK help-all", p.returncode == 0 and b"PYTHONHOME" in p.stdout and b"-X dev" in p.stdout)
p = subprocess.run([sys.executable, "-E", "-z"], capture_output=True)
print("OK unknown short", p.returncode != 0 and b"Unknown option: -z" in p.stderr and p.stdout == b"")
p = subprocess.run([sys.executable, "-I", "--unknown-option"], capture_output=True, text=True)
print("OK unknown long", p.returncode != 0 and p.stderr.startswith("unknown option --unknown-option\nusage: "))
p = subprocess.run([sys.executable, "-X", "frozen_modules=", "-c", "print(123)"], capture_output=True, text=True)
print("OK frozen_modules=", p.returncode == 0 and p.stdout.strip() == "123")
