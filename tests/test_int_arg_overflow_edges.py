# Integer-argument overflow wording and range edges in socket, _multiprocessing,
# and _posixshmem.

import _multiprocessing
import _posixshmem
import socket

CASES = [
    ("socket(huge)", lambda: socket.socket(1 << 100)),
    ("socket(1<<31)", lambda: socket.socket(1 << 31)),
    ("socket(fileno=1<<63)", lambda: socket.socket(fileno=1 << 63)),
    ("socket(fileno=-(1<<63)-1)", lambda: socket.socket(fileno=-(1 << 63) - 1)),
    ("socket(fileno=-1)", lambda: socket.socket(fileno=-1)),
    ("socket(fileno=-(1<<31))", lambda: socket.socket(fileno=-(1 << 31))),
    ("socket(fileno=-(1<<32))", lambda: socket.socket(fileno=-(1 << 32))),
    ("socket(fileno=1<<31)", lambda: socket.socket(fileno=1 << 31)),
    ("SemLock(1<<31)", lambda: _multiprocessing.SemLock(1 << 31, 1, 1, "/x", False)),
    ("SemLock(1<<100)", lambda: _multiprocessing.SemLock(1 << 100, 1, 1, "/x", False)),
    ("shm_open(1<<31)", lambda: _posixshmem.shm_open("/x", 1 << 31)),
    ("shm_open(1<<100)", lambda: _posixshmem.shm_open("/x", 1 << 100)),
]

for label, fn in CASES:
    try:
        fn()
        print(label, "OK")
    except OSError as e:
        print(label, type(e).__name__, e.errno)
    except Exception as e:
        print(label, type(e).__name__, str(e))
