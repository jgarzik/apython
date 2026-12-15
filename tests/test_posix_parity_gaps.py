"""Verify POSIX/os Linux parity gaps, _path_normpath, and no leaked internal helpers."""

import os
import posix
import sys
import tempfile


# 1. Constants
for name in (
    "O_FSYNC", "MFD_HUGETLB", "MFD_HUGE_SHIFT",
    "MFD_HUGE_MASK", "MFD_HUGE_64KB", "MFD_HUGE_512KB", "MFD_HUGE_1MB",
    "MFD_HUGE_2MB", "MFD_HUGE_8MB", "MFD_HUGE_16MB", "MFD_HUGE_32MB",
    "MFD_HUGE_256MB", "MFD_HUGE_512MB", "MFD_HUGE_1GB", "MFD_HUGE_2GB",
    "MFD_HUGE_16GB",
):
    print(name, hex(getattr(os, name)), getattr(os, name) == getattr(posix, name))

if sys.version_info >= (3, 12, 12):
    assert os.PIDFD_NONBLOCK == posix.PIDFD_NONBLOCK == 0x800

# 2. Functions
print("ctermid:", os.ctermid())
la = os.getloadavg()
print("getloadavg:", isinstance(la, tuple) and len(la) == 3 and all(isinstance(x, float) for x in la))
print("nice0:", isinstance(os.nice(0), int))

with tempfile.TemporaryFile() as f:
    os.fdatasync(f.fileno())
    print("fdatasync: ok")
    for fn in (os.ttyname, os.tcgetpgrp):
        try:
            fn(f.fileno())
            print(fn.__name__, "NO_ERR")
        except OSError:
            print(fn.__name__, "OSError")

try:
    os.killpg(0x3FFFFFFF, 0)
    print("killpg: NO_ERR")
except OSError:
    print("killpg: OSError")

print("has_getlogin:", callable(os.getlogin))
print("has_sync:", callable(os.sync))

# 3. _path_normpath (exposed via os.path.normpath in 3.12.12)
class MyPath:
    def __init__(self, p):
        self.p = p
    def __fspath__(self):
        return self.p

for label, p in [
    ("empty", ""), ("dot", "."), ("dot_slash", "./"), ("dd", ".."),
    ("dd_slash", "../"), ("root", "/"), ("root2", "//"), ("root3", "///"),
    ("root3_ab", "///a/b"), ("root2_ab", "//a/b"), ("a_dot_b", "a/./b"),
    ("a_dd_b", "a/../b"), ("root_dd_a", "/../a"), ("root2_dd_a", "//../a"),
    ("ab_dd", "a/b/.."), ("ab_dddd", "a/b/../.."), ("dddd", "../.."),
    ("a_dddd_b", "a/../../b"), ("root_a_dddd_b", "/a/../../b"),
    ("root2_a_dddd_b", "//a/../../b"), ("nul_str", "a\x00b"),
    ("b_empty", b""), ("b_root3", b"///a/b/../c"), ("b_root2", b"//a/../b"),
    ("b_nul", b"a\x00b"), ("pathlike_str", MyPath("x/./y/../z")),
    ("pathlike_bytes", MyPath(b"x/./y/../z")),
]:
    print("norm:", label, "->", repr(os.path.normpath(p)))

try:
    os.path.normpath(123)
except TypeError:
    print("norm_bad_type: TypeError")
if sys.version_info >= (3, 12, 12):
    assert os.path.normpath is posix._path_normpath

# 4. No leaked internal syscall helpers on os
print("no_leaks:", [hasattr(os, k) for k in ("fcntl", "flock", "ioctl", "prlimit", "getrusage")])
