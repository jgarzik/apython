# How a native function words a wrong argument count goes by how CPython parses
# its arguments, and every one of them has a limit.  Also which module a
# function says it is from, when a private half of that module holds it.
import _abc
import _asyncio
import _functools
import _imp
import _io
import _signal
import _struct
import _thread
import faulthandler
import gc
import marshal
import math
import posix
import signal
import sys
import time
import unicodedata


def show(f, *a, **k):
    try:
        r = f(*a, **k)
    except TypeError as e:
        r = e
    print(getattr(f, "__name__", f), "->", r)


many = [None] * 9
for f in (time.monotonic, time.sleep, posix.cpu_count, posix.pipe, posix.setsid,
          _thread.get_ident, sys.exc_info, sys.gettrace, gc.is_tracked, gc.get_count,
          _functools.reduce, _functools.cmp_to_key, _struct.unpack,
          _struct.iter_unpack, math.log, math.perm, math.isclose,
          unicodedata.decimal, posix.fstatvfs, posix.lseek, posix.read,
          posix.fchown, posix.rename, _signal.alarm, _signal.strsignal,
          _asyncio.get_running_loop, _imp.acquire_lock, marshal.loads,
          marshal.dumps, marshal.dump, len, abs, hex, eval, exec, round,
          _abc._reset_registry, faulthandler.disable, signal.pause):
    show(f, *many)

s = "a"
for f in (s.split, s.encode, s.expandtabs, s.upper, s.join, s.find, (1).to_bytes,
          (1).bit_length, (1).__reduce_ex__, [].append, [].pop, {}.get, {}.copy,
          {}.pop, b"".hex, b"".join, (1,).index, _io.BytesIO().read,
          _io.BytesIO().readable, _io.BytesIO().close, (x for x in ()).close,
          ValueError().with_traceback):
    show(f, *many)

print("--- too few")
for f in (_struct.unpack, posix.lseek, time.sleep, _functools.reduce,
          {}.get, [].append, len):
    show(f)

print("--- keywords")
for f in (_functools.reduce, _abc._reset_registry, time.sleep, len, [].append,
          _struct.unpack):
    show(f, zzz=1)
    show(f, 1, zzz=1)


class D(dict):
    pass


d = D()
show(d.copy, 1)                         # bound: the receiver's type
try:
    d.copy(1)                           # loaded as a method: the owner
except TypeError as e:
    print(e)

# Twice, for the call that finds the limit and the ones after it.
for _ in range(3):
    for i in range(2):
        try:
            posix.cpu_count(*many[:i])
        except TypeError as e:
            print(e)

print("--- modules")
for f in (_signal.alarm, _signal.getsignal, _asyncio.get_event_loop, _thread._count,
          _thread.get_ident, faulthandler.disable, faulthandler.is_enabled,
          _imp.acquire_lock, _imp.lock_held, marshal.loads, len):
    print(f.__name__, f.__module__)


class Pair(_io.BufferedRWPair):
    pass


print(type(Pair(_io.BytesIO(b"abc"), _io.BytesIO())).__mro__[1])
