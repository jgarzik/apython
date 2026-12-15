"""Stdlib modules PEP 578 sys.audit conformance tests (socket, fcntl, resource, signal, array, pickle, ctypes, mmap)."""

import array
import ctypes
import _ctypes
import fcntl
import mmap
import pickle
import _pickle
import resource
import signal
import socket
import sys
import tempfile
import threading


events = []
block_event = None


def hook(event, args):
    if block_event is not None and event == block_event:
        raise RuntimeError(f"blocked:{event}")
    events.append((event, args))


sys.addaudithook(hook)


def clear():
    events.clear()


def expect_blocked(ev_name, fn):
    global block_event
    block_event = ev_name
    try:
        try:
            fn()
            assert False, f"expected RuntimeError for {ev_name}"
        except RuntimeError as exc:
            assert str(exc) == f"blocked:{ev_name}", str(exc)
    finally:
        block_event = None


# 1. array.__new__
clear()
a1 = array.array("i")
a2 = array.array("i", [1, 2])
got = [(e, a) for e, a in events if e.startswith("array.")]
assert got == [
    ("array.__new__", ("i", None)),
    ("array.__new__", ("i", [1, 2])),
], got
expect_blocked("array.__new__", lambda: array.array("i", [3]))
print("array ok")


# 2. signal.pthread_kill
clear()
tid = threading.get_ident()
signal.pthread_kill(tid, 0)
got = [(e, a) for e, a in events if e.startswith("signal.")]
assert got == [("signal.pthread_kill", (tid, 0))], got
expect_blocked("signal.pthread_kill", lambda: signal.pthread_kill(tid, 0))
print("signal ok")


# 3. fcntl.{fcntl, flock, lockf, ioctl}
clear()
with tempfile.TemporaryFile() as f:
    fd = f.fileno()
    fcntl.fcntl(fd, fcntl.F_GETFD)
    fcntl.fcntl(fd, fcntl.F_SETFD, fcntl.FD_CLOEXEC)
    fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    fcntl.flock(fd, fcntl.LOCK_UN)
    fcntl.lockf(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    fcntl.lockf(fd, fcntl.LOCK_UN, 10, 0, 0)
    try:
        fcntl.ioctl(fd, 0x541B, b"\x00\x00\x00\x00")
    except OSError:
        pass
    got = [(e, a) for e, a in events if e.startswith("fcntl.")]
    assert got == [
        ("fcntl.fcntl", (fd, fcntl.F_GETFD, None)),
        ("fcntl.fcntl", (fd, fcntl.F_SETFD, fcntl.FD_CLOEXEC)),
        ("fcntl.flock", (fd, fcntl.LOCK_SH | fcntl.LOCK_NB)),
        ("fcntl.flock", (fd, fcntl.LOCK_UN)),
        ("fcntl.lockf", (fd, fcntl.LOCK_SH | fcntl.LOCK_NB, None, None, 0)),
        ("fcntl.lockf", (fd, fcntl.LOCK_UN, 10, 0, 0)),
        ("fcntl.ioctl", (fd, 0x541B, b"\x00\x00\x00\x00")),
    ], got
    expect_blocked("fcntl.fcntl", lambda: fcntl.fcntl(fd, fcntl.F_GETFD))
    expect_blocked("fcntl.flock", lambda: fcntl.flock(fd, fcntl.LOCK_UN))
    expect_blocked("fcntl.lockf", lambda: fcntl.lockf(fd, fcntl.LOCK_UN))
    expect_blocked("fcntl.ioctl", lambda: fcntl.ioctl(fd, 0x541B, b"\x00\x00\x00\x00"))
print("fcntl ok")


# 4. resource.{setrlimit, prlimit}
clear()
lim = resource.getrlimit(resource.RLIMIT_NOFILE)
resource.setrlimit(resource.RLIMIT_NOFILE, lim)
resource.prlimit(0, resource.RLIMIT_NOFILE)
resource.prlimit(0, resource.RLIMIT_NOFILE, lim)
got = [(e, a) for e, a in events if e.startswith("resource.")]
assert got == [
    ("resource.setrlimit", (resource.RLIMIT_NOFILE, lim)),
    ("resource.prlimit", (0, resource.RLIMIT_NOFILE, None)),
    ("resource.prlimit", (0, resource.RLIMIT_NOFILE, lim)),
], got
expect_blocked("resource.setrlimit", lambda: resource.setrlimit(resource.RLIMIT_NOFILE, lim))
expect_blocked("resource.prlimit", lambda: resource.prlimit(0, resource.RLIMIT_NOFILE))
print("resource ok")


# 5. socket.*
clear()
socket.gethostname()
socket.getaddrinfo("127.0.0.1", 80)
socket.getnameinfo(("127.0.0.1", 80), 0)
socket.gethostbyname("127.0.0.1")
socket.gethostbyname_ex("127.0.0.1")
try:
    socket.gethostbyaddr("127.0.0.1")
except OSError:
    pass
try:
    socket.getservbyname("http")
except OSError:
    pass
try:
    socket.getservbyname("http", "tcp")
except OSError:
    pass
try:
    socket.getservbyport(80)
except OSError:
    pass
try:
    socket.getservbyport(80, "tcp")
except OSError:
    pass
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", 0))
addr = s.getsockname()
s.sendto(b"hi", addr)
s.sendmsg([b"hi"], [], 0, addr)
s.close()
try:
    socket.sethostname("apython-test-host")
except OSError:
    pass

got = [
    (e, tuple("SOCK" if x is s else x for x in a))
    for e, a in events
    if e.startswith("socket.")
]
assert got == [
    ("socket.gethostname", ()),
    ("socket.getaddrinfo", ("127.0.0.1", 80, 0, 0, 0)),
    ("socket.getnameinfo", (("127.0.0.1", 80),)),
    ("socket.gethostbyname", ("127.0.0.1",)),
    ("socket.gethostbyname", ("127.0.0.1",)),
    ("socket.gethostbyaddr", ("127.0.0.1",)),
    ("socket.getservbyname", ("http", None)),
    ("socket.getservbyname", ("http", "tcp")),
    ("socket.getservbyport", (80, None)),
    ("socket.getservbyport", (80, "tcp")),
    ("socket.__new__", ("SOCK", socket.AF_INET, socket.SOCK_DGRAM, 0)),
    ("socket.bind", ("SOCK", ("127.0.0.1", 0))),
    ("socket.sendto", ("SOCK", addr)),
    ("socket.sendmsg", ("SOCK", addr)),
    ("socket.sethostname", (b"apython-test-host",)),
], got
expect_blocked("socket.getaddrinfo", lambda: socket.getaddrinfo("127.0.0.1", 80))
expect_blocked("socket.sethostname", lambda: socket.sethostname("nope"))
print("socket ok")


# 6. pickle.find_class (both pickle and _pickle)
clear()
data = _pickle.dumps(complex(1, 2))
assert _pickle.loads(data) == complex(1, 2)
assert pickle.loads(data) == complex(1, 2)
got = [(e, a) for e, a in events if e == "pickle.find_class"]
assert got == [
    ("pickle.find_class", ("builtins", "complex")),
    ("pickle.find_class", ("builtins", "complex")),
], got
expect_blocked("pickle.find_class", lambda: _pickle.loads(data))
print("pickle ok")


# 7. mmap.__new__
clear()
m = mmap.mmap(-1, 16)
m.close()
got = [(e, a) for e, a in events if e == "mmap.__new__"]
assert len(got) == 1 and got[0][1][:2] == (-1, 16), got
expect_blocked("mmap.__new__", lambda: mmap.mmap(-1, 16))
print("mmap ok")


# 8. ctypes.{get_errno, set_errno, call_function}
clear()
ctypes.get_errno()
ctypes.set_errno(0)
got = [(e, a) for e, a in events if e.startswith("ctypes.")]
assert got == [
    ("ctypes.get_errno", ()),
    ("ctypes.set_errno", (0,)),
], got
expect_blocked("ctypes.get_errno", ctypes.get_errno)
expect_blocked("ctypes.set_errno", lambda: ctypes.set_errno(0))
expect_blocked("ctypes.call_function", lambda: _ctypes.call_function(0x1000, ()))
print("ctypes ok")

print("ALL OK")
