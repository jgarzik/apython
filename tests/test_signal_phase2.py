"""Differential tests for Phase 2 signal additions."""
import os
import signal
import threading

# Constants
assert signal.SIG_BLOCK == 0
assert signal.SIG_UNBLOCK == 1
assert signal.SIG_SETMASK == 2
assert isinstance(signal.SIG_BLOCK, signal.Sigmasks)
assert signal.SIGRTMIN >= 32
assert signal.SIGRTMAX >= signal.SIGRTMIN

# Out-of-range strsignal raises ValueError
try:
    signal.strsignal(4242)
    assert False, "strsignal(4242) should raise ValueError"
except ValueError:
    pass

# pthread_sigmask + sigpending + sigwait + sigwaitinfo + sigtimedwait + pthread_kill
old = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGUSR1})
try:
    assert signal.SIGUSR1 in signal.pthread_sigmask(signal.SIG_BLOCK, set())

    # sigtimedwait with 0 timeout when no signal pending -> None
    assert signal.sigtimedwait({signal.SIGUSR1}, 0) is None
    assert signal.sigtimedwait({signal.SIGUSR1}, 0.01) is None

    # pthread_kill to self while blocked -> shows up in sigpending
    signal.pthread_kill(threading.get_ident(), signal.SIGUSR1)
    pend = signal.sigpending()
    assert signal.SIGUSR1 in pend

    # sigwait consumes it
    got = signal.sigwait({signal.SIGUSR1})
    assert got == signal.SIGUSR1
    assert isinstance(got, signal.Signals)
    assert signal.SIGUSR1 not in signal.sigpending()

    # sigwaitinfo consumes it and returns struct_siginfo
    signal.pthread_kill(threading.get_ident(), signal.SIGUSR1)
    info = signal.sigwaitinfo({signal.SIGUSR1})
    assert isinstance(info, signal.struct_siginfo)
    assert info.si_signo == signal.SIGUSR1
    assert info.si_pid == os.getpid()
    assert info.si_uid == os.getuid()
    assert len(info) == 7

    # sigtimedwait consumes it and returns struct_siginfo
    signal.pthread_kill(threading.get_ident(), signal.SIGUSR1)
    info2 = signal.sigtimedwait({signal.SIGUSR1}, 1.0)
    assert isinstance(info2, signal.struct_siginfo)
    assert info2.si_signo == signal.SIGUSR1
    assert info2.si_pid == os.getpid()

    # negative timeout -> ValueError
    try:
        signal.sigtimedwait({signal.SIGUSR1}, -1)
        assert False
    except ValueError:
        pass
finally:
    signal.pthread_sigmask(signal.SIG_SETMASK, old)

# pidfd_send_signal on self
if hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal"):
    pidfd = os.pidfd_open(os.getpid())
    try:
        signal.pidfd_send_signal(pidfd, 0)
    finally:
        os.close(pidfd)

print("signal_phase2_ok")
