"""Dump Python stacks on fatal signals, user signals, and timeouts."""

import signal as _signal
import sys as _sys

import _faulthandler
from _faulthandler import (
    cancel_dump_traceback_later, disable, is_enabled,
    _read_null, _sigabrt, _sigfpe, _sigsegv, _stack_overflow,
)
from operator import index as _index

__all__ = [
    "enable", "disable", "is_enabled", "dump_traceback",
    "register", "unregister",
    "dump_traceback_later", "cancel_dump_traceback_later",
]

_FATAL = frozenset((_signal.SIGILL, _signal.SIGABRT, _signal.SIGBUS,
                    _signal.SIGFPE, _signal.SIGSEGV))

def _destination(file):
    if file is None:
        file = _sys.stderr
        if file is None:
            raise RuntimeError("sys.stderr is None")
    elif isinstance(file, int):
        if file < 0:
            raise ValueError("file is not a valid file descriptor")
        return file, None
    fd = file.fileno()
    if not isinstance(fd, int) or not 0 <= fd < 2**31 - 1:
        raise RuntimeError("file.fileno() is not a valid file descriptor")
    try:
        file.flush()
    except BaseException:
        pass
    return fd, file


def enable(file=None, all_threads=True):
    """Enable traceback dumps for fatal signals."""
    fd, file = _destination(file)
    _faulthandler.enable(fd, bool(all_threads), file)


def dump_traceback(file=None, all_threads=True):
    """Write the current thread's stack, or all Python threads' stacks."""
    fd, file = _destination(file)
    _faulthandler.dump_traceback(fd, bool(all_threads))


def _signum(signum):
    signum = _index(signum)
    if not 0 < signum < _signal.NSIG:
        raise ValueError("signal number out of range")
    if signum in _FATAL:
        raise RuntimeError("signal %d cannot be registered, use enable() instead"
                           % signum)
    return signum


def register(signum, file=None, all_threads=True, chain=False):
    """Dump stacks when signum is received and optionally chain its handler."""
    signum = _signum(signum)
    fd, file = _destination(file)
    _faulthandler.register(signum, fd, bool(all_threads), bool(chain), file)


def unregister(signum):
    """Restore signum's previous handler and report whether it was registered."""
    return _faulthandler.unregister(_signum(signum))


def dump_traceback_later(timeout, repeat=False, file=None, exit=False):
    """Dump all threads after timeout seconds, even in a blocking native call."""
    # Unlike float(), the numeric argument converter does not accept strings.
    if isinstance(timeout, (str, bytes, bytearray)):
        raise TypeError("timeout must be a real number")
    timeout = float(timeout)
    if not timeout > 0:
        raise ValueError("timeout must be greater than 0")
    if timeout >= 9223372036.854776:
        raise OverflowError("timeout value is too large")
    micros = int(timeout * 1000000)
    if micros == 0:
        raise ValueError("timeout must be greater than 0")
    fd, file = _destination(file)
    seconds, fraction = divmod(micros, 1000000)
    hours, seconds = divmod(seconds, 3600)
    minutes, seconds = divmod(seconds, 60)
    when = "%d:%02d:%02d" % (hours, minutes, seconds)
    if fraction:
        when += ".%06d" % fraction
    header = ("Timeout (%s)!\n" % when).encode("ascii")
    _faulthandler.dump_traceback_later(fd, micros, bool(repeat), bool(exit),
                                       header, file)

import _impcore
_impcore._as_builtins(globals())
del _impcore
