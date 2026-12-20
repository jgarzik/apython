"""_thread - threads and the locks they wait on.

CPython's _thread is a C module.  Here the machine half is `_threadcore`
(src/modules/thread.asm): pthread_create and the entry point a new thread
starts at, the per-thread state, and a semaphore that gives the GIL up while
a thread waits on it.  This file is everything a program sees -- the lock
types, the argument checking and its wordings, the bootstrap every thread
runs under, the sentinels Thread.join waits on, thread-local storage and the
excepthook.

Free-threaded runtime: multiple threads run Python bytecode concurrently on
separate CPU cores with per-object locking and biased reference counting.
"""

import sys as _sys
import _threadcore as _core
from _iocore import _final_type

error = RuntimeError

# The longest timeout a blocking call accepts, in seconds: what fits in a
# signed 64-bit count of nanoseconds, as CPython's PY_TIMEOUT_MAX is.
TIMEOUT_MAX = 9223372036.0

get_ident = _core.get_ident
get_native_id = _core.get_native_id
_count = _core._count


LockType = _core.LockType
allocate_lock = _core.allocate_lock
allocate = _core.allocate
RLock = _core.RLock


def stack_size(size=0):
    """Set the stack size for threads started from now on; 0 is the
    platform's default.  Returns the previous setting."""
    if size != 0 and size < 32768:
        raise ValueError("size not valid: %d bytes" % (size,))
    return _core.set_stack_size(size)


def interrupt_main(signum=2):
    """Simulate the arrival of a signal in the main thread."""
    if signum < 1 or signum > 64:
        raise ValueError("signal number out of range")
    _core.interrupt_main(signum)


def exit():
    """Raise SystemExit, which ends the calling thread silently."""
    raise SystemExit


exit_thread = exit

_NO_KWARGS = object()


def start_new_thread(function, args, kwargs=_NO_KWARGS):
    """Start a new thread and return its identifier.

    The thread calls function(*args, **kwargs) and ends when that returns.
    An exception that escapes is reported and otherwise ignored.
    """
    if not callable(function):
        raise TypeError("first arg must be callable")
    if not isinstance(args, tuple):
        raise TypeError("2nd arg must be a tuple")
    raw_kw = None if kwargs is _NO_KWARGS else kwargs
    if kwargs is _NO_KWARGS:
        kwargs = {}
    elif not isinstance(kwargs, dict):
        raise TypeError("optional 3rd arg must be a dictionary")
    _sys.audit("_thread.start_new_thread", function, args, raw_kw)
    return _core.start(_bootstrap, function, args, kwargs)


start_new = start_new_thread


def _bootstrap(function, args, kwargs):
    """What every new thread runs: the bottom frame of its stack.

    Nothing may escape it -- there is no caller to catch it -- so the report
    of a failure is itself guarded.  Sentinels are released by thread_entry
    in src/modules/thread.asm only after function/args/kwargs and this frame
    have been dropped, matching CPython's _PyThreadState_Clear ordering.
    """
    try:
        function(*args, **kwargs)
    except SystemExit:
        pass
    except BaseException:
        try:
            _report_unraisable(function)
        except BaseException:
            pass


def _report_unraisable(function):
    import _impcore

    _exc_type, exc, _tb = _sys.exc_info()
    if exc is not None:
        _impcore._write_unraisable(
            exc, "Exception ignored in thread started by", function
        )


def _display(exc_type, exc, tb, file):
    """The traceback and the exception, to `file` -- which is whatever
    sys.stderr IS at the moment, the way CPython's PyErr_Display writes."""
    import traceback

    traceback.print_exception(exc_type, exc, tb, file=file)
    file.flush()


def daemon_threads_allowed():
    """Whether a thread may be made a daemon.  CPython says no in a
    subinterpreter that owns its GIL; here there is one interpreter, so the
    answer is yes.  threading reads this at import time."""
    return True


def _is_main_interpreter():
    """There is only one."""
    return True


def _set_sentinel():
    """A lock that is released when the calling thread ends.

    Comes back UNLOCKED: Thread._set_tstate_lock takes it itself, and
    Thread.join then waits by trying to take it again, which succeeds only
    once the thread that asked for it is gone.  The bootstrap releases it;
    for the main thread, threading._shutdown does.

    A thread holds this for its whole life, so it is not an ordinary lock: one
    of those puts off merging the objects other threads dropped.
    """
    sentinel = _core.sentinel_lock()
    _core.thread_dict().setdefault("sentinels", []).append(sentinel)
    return sentinel


def _field(index):
    return property(lambda self: self[index])


@_final_type
class _ExceptHookArgs(tuple):
    """ExceptHookArgs

Type used to pass arguments to threading.excepthook."""

    __slots__ = ()
    __module__ = "_thread"
    n_fields = n_sequence_fields = 4
    n_unnamed_fields = 0
    __match_args__ = ("exc_type", "exc_value", "exc_traceback", "thread")

    def __new__(cls, sequence, dict=None):
        try:
            sequence = tuple(sequence)
        except TypeError:
            raise TypeError("constructor requires a sequence") from None
        if len(sequence) != 4:
            raise TypeError("_thread._ExceptHookArgs() takes a 4-sequence "
                            "(%d-sequence given)" % len(sequence))
        return tuple.__new__(cls, sequence)

    exc_type, exc_value, exc_traceback, thread = map(_field, range(4))

    def __reduce__(self):
        return type(self), (tuple(self), {})

    def __repr__(self):
        return ("_thread._ExceptHookArgs(exc_type=%r, exc_value=%r, "
                "exc_traceback=%r, thread=%r)" % tuple(self))


del _field


def _excepthook(args):
    """Report an exception that escaped a thread's run().

    threading imports this in preference to a pure-Python fallback. A
    SystemExit is silent, as it is in CPython.
    """
    if type(args) is not _ExceptHookArgs:
        raise TypeError("_thread.excepthook argument type must be ExceptHookArgs")
    if args.exc_type is SystemExit:
        return
    stderr = getattr(_sys, "stderr", None)
    if stderr is None:
        if args.thread is not None:
            stderr = getattr(args.thread, "_stderr", None)
        if stderr is None:
            return
    if args.thread is not None:
        name = args.thread.name
    else:
        name = get_ident()
    print("Exception in thread %s:" % (name,), file=stderr)
    _display(args.exc_type, args.exc_value, args.exc_traceback, stderr)


_local = _core._local


# sys.getswitchinterval / sys.setswitchinterval.  They belong to sys, and
# they are here because the thing they adjust is: the interval a thread
# waits for the GIL before asking its holder to let go.  This module is
# imported while the interpreter starts, so they are in place before any
# program can ask.
def _getswitchinterval():
    """Return the current thread switch interval; see setswitchinterval()."""
    return _core.get_interval() / 1e9


def _setswitchinterval(interval):
    """Set the ideal thread switching delay inside the Python interpreter.

    The actual frequency of switching threads can be lower if the
    interpreter executes long sequences of uninterruptible code (this is
    implementation-specific and workload-dependent).

    The parameter must represent the desired switching delay in seconds; a
    typical value is 0.005 (5 milliseconds)."""
    if not isinstance(interval, (int, float)):
        raise TypeError("must be real number, not %s" % (type(interval).__name__,))
    if interval <= 0:
        raise ValueError("switch interval must be strictly positive")
    _core.set_interval(int(interval * 1e9))


import _impcore
_impcore._as_builtins(globals())


def _install_sys():
    import sys

    names = {"__name__": "sys", "getswitchinterval": _getswitchinterval,
             "setswitchinterval": _setswitchinterval}
    _impcore._as_builtins(names)
    sys.getswitchinterval = names["getswitchinterval"]
    sys.setswitchinterval = names["setswitchinterval"]


_install_sys()
del _impcore, _final_type
