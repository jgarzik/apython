"""Dump Python stacks on fatal signals, user signals, and timeouts."""

import signal
import sys

import _faulthandler
from _faulthandler import disable, is_enabled, _read_null, _sigabrt, _sigfpe, _sigsegv

__all__ = [
    "enable", "disable", "is_enabled", "dump_traceback",
    "register", "unregister",
    "dump_traceback_later", "cancel_dump_traceback_later",
]

_state = {"registered": {}, "later": None}


def _destination(file):
    if file is None:
        file = sys.stderr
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


def _fileno(file):
    return _destination(file)[0]


def _write(fd, text):
    import os
    data = text.encode("utf-8", "backslashreplace")
    while data:
        n = os.write(fd, data)
        if n <= 0:
            break
        data = data[n:]


def _dump(fd, frame):
    lines = ["Stack (most recent call first):\n"]
    while frame is not None:
        code = frame.f_code
        lines.append('  File "%s", line %d in %s\n'
                     % (code.co_filename, frame.f_lineno, code.co_name))
        frame = frame.f_back
    _write(fd, "".join(lines))


def _make_handler(fd, previous):
    def handler(signum, frame):
        _dump(fd, frame)
        if callable(previous):
            previous(signum, frame)
    return handler


def register(signum, file=None, all_threads=True, chain=False):
    """Dump a traceback when `signum` is received, then optionally chain."""
    signum = int(signum)
    fd = _fileno(file)
    previous = signal.getsignal(signum)
    handler = _make_handler(fd, previous if chain else None)
    signal.signal(signum, handler)
    _state["registered"][signum] = (fd, chain, previous)


def unregister(signum):
    """Undo register(); True when it had been registered."""
    signum = int(signum)
    entry = _state["registered"].pop(signum, None)
    if entry is None:
        return False
    previous = entry[2]
    try:
        signal.signal(signum, previous if previous is not None
                      else signal.SIG_DFL)
    except (OSError, ValueError, RuntimeError):
        pass
    return True


def dump_traceback_later(timeout, repeat=False, file=None, exit=False):
    """Dump a traceback after `timeout` seconds, as a watchdog.

    signal.setitimer with SIGALRM, so it fires wherever a Python-level signal
    handler can run -- which is at the top of an instruction, and therefore
    not inside a C loop that never returns.
    """
    if timeout <= 0:
        raise ValueError("timeout must be greater than 0")
    fd = _fileno(file)

    def fired(signum, frame):
        _write(fd, "Timeout (%s)!\n" % (_format_timeout(timeout),))
        _dump(fd, frame)
        if exit:
            import os
            os._exit(1)
        if not repeat:
            cancel_dump_traceback_later()

    signal.signal(signal.SIGALRM, fired)
    interval = timeout if repeat else 0.0
    signal.setitimer(signal.ITIMER_REAL, timeout, interval)
    _state["later"] = (fd, exit)


def cancel_dump_traceback_later():
    """Disarm the watchdog dump_traceback_later armed."""
    if _state["later"] is None:
        return
    try:
        signal.setitimer(signal.ITIMER_REAL, 0.0, 0.0)
        signal.signal(signal.SIGALRM, signal.SIG_DFL)
    except (OSError, ValueError, RuntimeError):
        pass
    _state["later"] = None


def _format_timeout(seconds):
    seconds = int(seconds)
    hours, seconds = divmod(seconds, 3600)
    minutes, seconds = divmod(seconds, 60)
    return "%d:%02d:%02d" % (hours, minutes, seconds)
