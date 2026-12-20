# A traceback has no entry for what is a C function in CPython, and here is
# often Python: the files right in lib/.

import codecs
import collections
import io
import locale
import mmap
import pickle
import random
import select
import sqlite3
import _thread
import traceback

CASES = (
    lambda: "\udcff".encode(), lambda: "\xe9".encode("ascii"),
    lambda: b"\xff".decode("no such codec"), lambda: codecs.lookup("no such codec"),
    lambda: b"\x81".decode("cp1252"), lambda: b"\xff\xff".decode("shift_jis"),
    lambda: codecs.utf_8_encode(1), lambda: select.select([object()], [], []),
    lambda: random.getrandbits(-1), lambda: open("/nonexistent"),
    lambda: io.TextIOWrapper(1), lambda: _thread.start_new_thread(1, ()),
    lambda: sqlite3.connect(":memory:").execute("zz"),
    lambda: collections.defaultdict(1), lambda: mmap.mmap(-1, 0),
    lambda: pickle.loads(b"zz"), lambda: locale.setlocale(99, "x"))

for case in CASES:
    try:
        case()
    except Exception as e:
        print(type(e).__name__, e,
              [(f.filename.rpartition("/")[2], f.name)
               for f in traceback.extract_tb(e.__traceback__)])


# What the built-in called back does have one.
def handler(e):
    1 / 0


codecs.register_error("test.broken", handler)
try:
    "\xe9".encode("ascii", "test.broken")
except ZeroDivisionError as e:
    print([f.name for f in traceback.extract_tb(e.__traceback__)])


class Raw(io.RawIOBase):
    def readable(self):
        return True

    def readinto(self, b):
        raise ValueError("mine")


try:
    io.TextIOWrapper(io.BufferedReader(Raw())).read()
except ValueError as e:
    print([f.name for f in traceback.extract_tb(e.__traceback__)])


# An error nobody can catch is reported with the frame it came from.
import sys


def report(unraisable):
    print(unraisable.err_msg, [f.name for f in traceback.extract_tb(unraisable.exc_traceback)])


sys.unraisablehook = report


class Broken:
    def __del__(self):
        raise ValueError("gone")


def drop():
    Broken()


drop()
