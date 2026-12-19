# The functions of native modules: what they are, that they do not bind as
# methods, and what they say about a wrong number of arguments.
import _bisect
import _codecs
import _imp
import _io
import _signal
import _socket
import _string
import _thread
import fcntl
import os
import pickle
import posix
import resource
import select
import sys
import termios
import time
import types
import warnings
import zlib

with warnings.catch_warnings():
    warnings.simplefilter("ignore")
    import audioop

functions = [
    _bisect.bisect_left, _bisect.insort_right, _codecs.ascii_decode,
    _codecs.charmap_build, _codecs.encode, _codecs.lookup,
    _codecs.utf_8_decode, _codecs.utf_8_encode, _imp.is_builtin,
    _io.open_code, _io.text_encoding, _signal.getsignal, _signal.alarm,
    _signal.pthread_sigmask, _signal.setitimer, _signal.valid_signals,
    _socket.gethostbyname, _socket.htons, _socket.inet_aton, _socket.ntohs,
    _string.formatter_parser, _thread.start_new_thread, _thread.stack_size,
    audioop.add, audioop.rms,
    fcntl.flock, fcntl.ioctl, resource.getpagesize, resource.getrlimit,
    select.poll, select.select, sys.getswitchinterval, sys.setswitchinterval,
    termios.tcdrain, termios.tcgetattr, time.strptime, zlib.crc32,
    zlib.compress, zlib.decompressobj,
]

for f in functions:
    print("--", f, f.__module__, f.__name__, f.__qualname__)
    print(type(f) is types.BuiltinFunctionType, f.__self__.__name__,
          f.__text_signature__, pickle.loads(pickle.dumps(f)) is f)
    print(repr(f.__doc__)[:60])

    class Holder:
        held = f

    print(Holder().held is f)
    for args in (), (object(),) * 30:
        if args or f not in (select.poll, _signal.valid_signals,
                             resource.getpagesize, sys.getswitchinterval,
                             _thread.stack_size, zlib.decompressobj):
            try:
                f(*args)
            except TypeError as e:
                print(len(args), e)

print("-- one argument missing")
for call in (lambda: _bisect.bisect_left([]),
             lambda: _bisect.bisect_left(x=1),
             lambda: _bisect.bisect_left(a=[]),
             lambda: posix.open("/"),
             lambda: posix.open(flags=0),
             lambda: posix.open(path="/"),
             lambda: fcntl.flock(1),
             lambda: _codecs.encode(),
             lambda: _codecs.encode(errors="strict"),
             lambda: resource.setrlimit(1),
             lambda: _bisect.bisect_left(x=1, a=[1, 2]),
             lambda: _codecs.encode(obj="x"),
             lambda: _codecs.encode(encoding="ascii", obj="x")):
    try:
        print(call())
    except TypeError as e:
        print(e)

print("-- keywords refused")
for call in (lambda: resource.getpagesize(a=1), lambda: zlib.crc32(data=b""),
             lambda: _socket.htons(x=1), lambda: fcntl.flock(fd=1),
             lambda: select.select(rlist=[]), lambda: audioop.rms(width=1)):
    try:
        print(call())
    except TypeError as e:
        print(e)

print("-- enumerate")
for args, kwargs in (((), {}), ((1, 2, 3), {}), (([],), {"x": 1}),
                     ((), {"start": 1}), (([], 1), {"start": 1}),
                     ((), {"iterable": "ab", "start": 3})):
    try:
        print(list(enumerate(*args, **kwargs)))
    except TypeError as e:
        print(e)

print("-- a descriptor, or something with fileno()")


class Descriptor:
    def __init__(self, answer):
        self.answer = answer

    def fileno(self):
        if isinstance(self.answer, Exception):
            raise self.answer
        return self.answer


class Bare:
    pass


with open(__file__ if __file__.endswith(".py") else "/dev/null", "rb") as file:
    wrong = [Descriptor("3"), Descriptor(None), Descriptor(-5),
             Descriptor(2**40), Descriptor(KeyError("no")), Bare(), "x", 1.5,
             None, -1, -7, 2**40]
    for name, rest in (("fdatasync", ()), ("fsync", ()), ("fchdir", ()),
                       ("fpathconf", ("PC_NAME_MAX",)), ("setns", ()),
                       ("eventfd_read", ()), ("eventfd_write", (1,)),
                       ("login_tty", ())):
        f = getattr(os, name)
        if name == "fpathconf":
            print(name, f(file, *rest) == f(file.fileno(), *rest))
        for what in wrong:
            try:
                print(name, f(what, *rest))
            except (TypeError, ValueError, OverflowError, KeyError) as e:
                print(name, type(e).__name__, e)

directory = os.open("/", os.O_RDONLY)
os.fchdir(Descriptor(directory))
print(os.getcwd())
os.close(directory)
event = os.eventfd(0)
os.eventfd_write(Descriptor(event), 7)
print(os.eventfd_read(Descriptor(event)))
os.close(event)

print("-- struct sequences")
for args in (), (1, 2, 3):
    try:
        os.stat_result(*args)
    except TypeError as e:
        print(e)
for args in (), (1, 2, 3, 4):
    try:
        os.sched_param(*args)
    except TypeError as e:
        print(e)
