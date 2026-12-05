"""Differential tests for Phase 2 posix syscalls and validation fixes."""

import os
import posix
import selectors
import sys


def test_priority_and_constants():
    p = os.getpriority(os.PRIO_PROCESS, 0)
    assert isinstance(p, int)
    os.setpriority(os.PRIO_PROCESS, 0, p)
    assert os.PRIO_PROCESS == 0
    assert os.PRIO_PGRP == 1
    assert os.PRIO_USER == 2
    assert os.CLONE_NEWUSER == 0x10000000
    assert hasattr(os, "unshare")
    assert hasattr(os, "setns")
    assert hasattr(os, "tcsetpgrp")
    assert os.execve in os.supports_fd
    print("priority_constants ok")


def test_noarg_and_validation():
    for name in (
        "getcwd", "getcwdb", "uname", "times", "getegid", "geteuid",
        "getgid", "getgroups", "getpid", "getpgrp", "getppid", "getuid",
    ):
        fn = getattr(posix, name)
        try:
            fn(1)
            assert False, name
        except TypeError:
            pass

    for bad in (1, None):
        try:
            os.register_at_fork(before=bad)
            assert False, bad
        except TypeError:
            pass

    try:
        os.stat(".", dir_fd="bad")
        assert False
    except TypeError as e:
        assert "should be integer or None, not" in str(e)

    if sys.version_info >= (3, 12, 5):
        for bad in (-2, 1 << 32):
            try:
                os.makedev(bad, 0)
                assert False
            except (ValueError, OverflowError):
                pass
        assert os.major(-1) == -1
        assert os.minor(-1) == -1
        assert os.makedev(-1, -1) == -1

    with selectors.PollSelector() as sel:
        assert sel is not None
    print("validation ok")


test_priority_and_constants()
test_noarg_and_validation()
