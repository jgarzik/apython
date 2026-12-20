"""fcntl - the two descriptor calls that are neither a read nor a write.

CPython's is C; here the raw syscalls are `posix.fcntl`, `posix.ioctl` and
`posix.flock` (src/modules/posixfd.asm and posix.asm) and everything above
them is Python, which is the split `_socketcore`/`lib/_socket.py` and
`_iocore`/`lib/_io.py` already use.  What is Python is the part that has no
syscall in it: the constants, the buffer rules, and `lockf`, which is `fcntl`
with a packed `struct flock`.

The constants are Linux's, which is the only platform this runs on; they are
asm/fcntl.h's numbers and not a guess -- `F_SETLK64` and `F_SETLK` really are
the same number on 64-bit Linux, where the two structs coincide.
"""

import posix as _posix
import struct as _struct
import sys as _sys
from _operator import index as _index

_UNSET = object()

__all__ = ["fcntl", "ioctl", "flock", "lockf"]

# --- commands ---------------------------------------------------------------
F_DUPFD = 0
F_GETFD = 1
F_SETFD = 2
F_GETFL = 3
F_SETFL = 4
F_GETLK = 5
F_SETLK = 6
F_SETLKW = 7
F_GETLK64 = 5
F_SETLK64 = 6
F_SETLKW64 = 7
F_SETOWN = 8
F_GETOWN = 9
F_SETSIG = 10
F_GETSIG = 11
F_OFD_GETLK = 36
F_OFD_SETLK = 37
F_OFD_SETLKW = 38
F_SETLEASE = 1024
F_GETLEASE = 1025
F_NOTIFY = 1026
F_DUPFD_CLOEXEC = 1030
F_SETPIPE_SZ = 1031
F_GETPIPE_SZ = 1032
F_ADD_SEALS = 1033
F_GET_SEALS = 1034

# --- descriptor flags -------------------------------------------------------
FD_CLOEXEC = 1
FASYNC = 8192

# --- lock types, for struct flock -------------------------------------------
F_RDLCK = 0
F_WRLCK = 1
F_UNLCK = 2
F_EXLCK = 4
F_SHLCK = 8

# --- flock(2) operations ----------------------------------------------------
LOCK_SH = 1
LOCK_EX = 2
LOCK_NB = 4
LOCK_UN = 8
LOCK_MAND = 32
LOCK_READ = 64
LOCK_WRITE = 128
LOCK_RW = 192

# --- F_NOTIFY events --------------------------------------------------------
DN_ACCESS = 1
DN_MODIFY = 2
DN_CREATE = 4
DN_DELETE = 8
DN_RENAME = 16
DN_ATTRIB = 32
DN_MULTISHOT = 2147483648

# --- memfd seals ------------------------------------------------------------
F_SEAL_SEAL = 1
F_SEAL_SHRINK = 2
F_SEAL_GROW = 4
F_SEAL_WRITE = 8

# --- two ioctls the module publishes ----------------------------------------
FICLONE = 1074041865
FICLONERANGE = 1075876877

# The longest argument either call copies, as in CPython.
_ARG_MAX = 1024


def _cint(value):
    value = _index(value)
    if not -0x80000000 <= value <= 0x7FFFFFFF:
        raise OverflowError("Python int too large to convert to C int")
    return value


def _offset(value):
    value = _index(value)
    if not -0x8000000000000000 <= value <= 0x7FFFFFFFFFFFFFFF:
        raise OverflowError("Python int too large to convert to C long")
    return value


def _fileno(obj):
    """CPython takes anything with fileno(), which is how a file object works
    where the documentation says "file descriptor"."""
    if isinstance(obj, int):
        fd = obj
    else:
        try:
            meth = obj.fileno
        except AttributeError:
            raise TypeError("argument must be an int, or have a fileno() method."
                            ) from None
        fd = meth()
        if not isinstance(fd, int):
            raise TypeError("fileno() returned a non-integer")
    if fd > 0x7FFFFFFF or fd < -0x80000000:
        raise OverflowError("Python int too large to convert to C int")
    if fd < 0:
        raise ValueError(
            "file descriptor cannot be a negative integer (%d)" % (fd,)
        )
    return fd


def fcntl(fd, cmd, arg=_UNSET):
    """Perform the fcntl() operation `cmd` on `fd`.

    `arg` is an int, a bytes or a str (which is taken as its bytes).  With a
    struct the result is a NEW bytes of the same length holding what the
    kernel wrote back -- F_GETLK is the call that uses it.
    """
    fd = _fileno(fd)
    cmd = _cint(cmd)
    _sys.audit("fcntl.fcntl", fd, cmd, None if arg is _UNSET else arg)
    if arg is _UNSET:
        arg = 0
    if isinstance(arg, str):
        arg = arg.encode()
    if isinstance(arg, bytes):
        if len(arg) > _ARG_MAX:
            raise ValueError("fcntl string arg too long")
        return _posix._fcntl(fd, cmd, bytes(arg))
    return _posix._fcntl(fd, cmd, _index(arg) & 0xFFFFFFFF)


def ioctl(fd, request, arg=_UNSET, mutate_flag=True):
    """Perform the ioctl() operation `request` on `fd`.

    With a WRITABLE buffer and a true mutate_flag the kernel's answer goes
    into that same object and the result is the call's own integer.  Any other
    buffer, or a str, gives a new bytes.
    """
    fd = _fileno(fd)
    request = _index(request) & 0xFFFFFFFF
    mutate_flag = bool(mutate_flag)
    _sys.audit("fcntl.ioctl", fd, request, None if arg is _UNSET else arg)
    if arg is _UNSET:
        arg = 0
    if isinstance(arg, str):
        arg = arg.encode()
    try:
        view = memoryview(arg)
    except TypeError:
        return _posix._ioctl(fd, request, arg)
    with view:
        if not view.c_contiguous:
            return _posix._ioctl(fd, request, arg)      # refused as no integer
        data = view.tobytes()
        if view.readonly or not mutate_flag:
            if len(data) > _ARG_MAX:
                raise ValueError("ioctl string arg too long")
            return _posix._ioctl(fd, request, data)
        # CPython gives the kernel a longer buffer itself; here it gets the
        # beginning of one, for no ioctl's struct is longer than that.
        data = _posix._ioctl(fd, request, data[:_ARG_MAX])
        if data:
            with view.cast("B") as flat:
                flat[:len(data)] = data
        return 0


def flock(fd, operation):
    """BSD advisory locking: a lock on the open FILE DESCRIPTION, released
    when the last descriptor referring to it is closed."""
    fd = _fileno(fd)
    operation = _cint(operation)
    _sys.audit("fcntl.flock", fd, operation)
    return _posix._flock(fd, operation)


# struct flock on 64-bit Linux: short l_type, short l_whence, off_t l_start,
# off_t l_len, pid_t l_pid -- with two bytes of tail padding, which `struct`
# supplies because the format is not '=' but native alignment.
_FLOCK = "hhqqi"


def lockf(fd, cmd, len=_UNSET, start=_UNSET, whence=0):
    """POSIX record locking, expressed the way `fcntl.lockf` expresses it.

    The same three flock(2) spellings are accepted for `cmd`, because that is
    what CPython accepts, and each becomes an F_SETLK/F_SETLKW with a lock
    type: LOCK_UN unlocks, LOCK_SH takes a read lock, LOCK_EX a write lock,
    and LOCK_NB chooses the non-blocking command.
    """
    fd = _fileno(fd)
    cmd = _cint(cmd)
    whence = _cint(whence)
    _sys.audit(
        "fcntl.lockf",
        fd,
        cmd,
        None if len is _UNSET else len,
        None if start is _UNSET else start,
        whence,
    )
    if cmd == LOCK_UN:
        l_type = F_UNLCK
    elif cmd & LOCK_SH:
        l_type = F_RDLCK
    elif cmd & LOCK_EX:
        l_type = F_WRLCK
    else:
        raise ValueError("unrecognized lockf argument")
    start = 0 if start is _UNSET else _offset(start)
    len = 0 if len is _UNSET else _offset(len)
    command = F_SETLK if cmd & LOCK_NB else F_SETLKW
    packed = _struct.pack(_FLOCK, l_type, whence, start, len, 0)
    _posix._fcntl(fd, command, packed)
    return None

import _impcore
_impcore._as_builtins(globals())
del _impcore
