"""POSIX / os PEP 578 sys.audit conformance tests."""

import os
import pathlib
import sys
import tempfile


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


def matching(prefix_or_exact, exact=False):
    if exact:
        return [(e, a) for e, a in events if e == prefix_or_exact]
    return [(e, a) for e, a in events if e == "open" or e.startswith(prefix_or_exact)]


with tempfile.TemporaryDirectory() as d:
    p = os.path.join(d, "f1")
    p2 = os.path.join(d, "f2")
    p3 = os.path.join(d, "f3")
    p4 = os.path.join(d, "f4")
    sub = os.path.join(d, "sub")

    # 1. open, ftruncate, fchmod, fchown, lockf
    clear()
    fd = os.open(p, os.O_CREAT | os.O_RDWR, 0o600)
    os.ftruncate(fd, 4)
    os.fchmod(fd, 0o600)
    os.fchown(fd, -1, -1)
    os.lockf(fd, os.F_TLOCK, 0)
    os.close(fd)
    got = matching("os.")
    assert got == [
        ("open", (p, None, os.O_CREAT | os.O_RDWR | os.O_CLOEXEC)),
        ("os.truncate", (fd, 4)),
        ("os.chmod", (fd, 0o600, -1)),
        ("os.chown", (fd, 0xFFFFFFFF, 0xFFFFFFFF, -1)),
        ("os.lockf", (fd, os.F_TLOCK, 0)),
    ], got
    print("fd ops ok")

    # 2. truncate, chmod, chown, lchown, utime
    clear()
    os.truncate(p, 2)
    os.chmod(p, 0o600)
    os.chown(p, -1, -1)
    os.lchown(p, -1, -1)
    os.utime(p, None)
    os.utime(p, (1000.0, 2000.0))
    os.utime(p, ns=(1000, 2000))
    got = matching("os.")
    assert got == [
        ("os.truncate", (p, 2)),
        ("os.chmod", (p, 0o600, -1)),
        ("os.chown", (p, 0xFFFFFFFF, 0xFFFFFFFF, -1)),
        ("os.chown", (p, 0xFFFFFFFF, 0xFFFFFFFF, -1)),
        ("os.utime", (p, None, None, -1)),
        ("os.utime", (p, (1000.0, 2000.0), None, -1)),
        ("os.utime", (p, None, (1000, 2000), -1)),
    ], got
    print("path metadata ok")

    # 3. link, rename, replace, symlink, remove, unlink, mkdir, listdir, scandir, chdir, fchdir, rmdir
    clear()
    os.link(p, p2)
    os.rename(p2, p3)
    os.replace(p3, p4)
    os.symlink(p, p2)
    os.remove(p2)
    os.unlink(p4)
    os.mkdir(sub, 0o700)
    os.listdir()
    os.listdir(d)
    os.listdir(pathlib.Path(d))
    with os.scandir() as it:
        pass
    with os.scandir(d) as it:
        pass
    old = os.getcwd()
    os.chdir(sub)
    dfd = os.open(old, os.O_RDONLY)
    os.fchdir(dfd)
    os.close(dfd)
    os.rmdir(sub)
    got = matching("os.")
    assert got == [
        ("os.link", (p, p2, -1, -1)),
        ("os.rename", (p2, p3, -1, -1)),
        ("os.rename", (p3, p4, -1, -1)),
        ("os.symlink", (p, p2, -1)),
        ("os.remove", (p2, -1)),
        ("os.remove", (p4, -1)),
        ("os.mkdir", (sub, 0o700, -1)),
        ("os.listdir", (None,)),
        ("os.listdir", (d,)),
        ("os.listdir", (d,)),
        ("os.scandir", (None,)),
        ("os.scandir", (d,)),
        ("os.chdir", (sub,)),
        ("open", (old, None, os.O_RDONLY | os.O_CLOEXEC)),
        ("os.chdir", (dfd,)),
        ("os.rmdir", (sub, -1)),
    ], got
    print("fs ops ok")

    # 4. dir_fd variants
    clear()
    dfd = os.open(d, os.O_RDONLY)
    os.mkdir("sub2", 0o700, dir_fd=dfd)
    os.chmod("f1", 0o600, dir_fd=dfd)
    os.chown("f1", -1, -1, dir_fd=dfd)
    os.utime("f1", None, dir_fd=dfd)
    os.link("f1", "f2", src_dir_fd=dfd, dst_dir_fd=dfd)
    os.rename("f2", "f3", src_dir_fd=dfd, dst_dir_fd=dfd)
    os.symlink("f1", "f4", dir_fd=dfd)
    os.unlink("f4", dir_fd=dfd)
    os.unlink("f3", dir_fd=dfd)
    os.rmdir("sub2", dir_fd=dfd)
    os.close(dfd)
    got = matching("os.")
    assert got == [
        ("open", (d, None, os.O_RDONLY | os.O_CLOEXEC)),
        ("os.mkdir", ("sub2", 0o700, dfd)),
        ("os.chmod", ("f1", 0o600, dfd)),
        ("os.chown", ("f1", 0xFFFFFFFF, 0xFFFFFFFF, dfd)),
        ("os.utime", ("f1", None, None, dfd)),
        ("os.link", ("f1", "f2", dfd, dfd)),
        ("os.rename", ("f2", "f3", dfd, dfd)),
        ("os.symlink", ("f1", "f4", dfd)),
        ("os.remove", ("f4", dfd)),
        ("os.remove", ("f3", dfd)),
        ("os.rmdir", ("sub2", dfd)),
    ], got
    print("dir_fd ops ok")

    # 5. xattr events (may raise OSError on tmpfs, audit still fires before syscall)
    clear()
    for call in (
        lambda: os.listxattr(p),
        lambda: os.getxattr(p, "user.foo"),
        lambda: os.setxattr(p, "user.foo", b"bar"),
        lambda: os.removexattr(p, "user.foo"),
    ):
        try:
            call()
        except OSError:
            pass
    got = matching("os.")
    assert got == [
        ("os.listxattr", (p,)),
        ("os.getxattr", (p, "user.foo")),
        ("os.setxattr", (p, "user.foo", b"bar", 0)),
        ("os.removexattr", (p, "user.foo")),
    ], got
    print("xattr ok")

    # 6. putenv, unsetenv, system, kill, killpg
    clear()
    os.putenv("AP_AUDIT_TEST_VAR", "1")
    os.unsetenv("AP_AUDIT_TEST_VAR")
    os.system("true")
    os.kill(os.getpid(), 0)
    os.killpg(os.getpgrp(), 0)
    got = matching("os.")
    assert got == [
        ("os.putenv", (b"AP_AUDIT_TEST_VAR", b"1")),
        ("os.unsetenv", (b"AP_AUDIT_TEST_VAR",)),
        ("os.system", (b"true",)),
        ("os.kill", (os.getpid(), 0)),
        ("os.killpg", (os.getpgrp(), 0)),
    ], got
    print("env/proc ok")

    # 7. fork, forkpty, exec, posix_spawn (blocked so safe & deterministic)
    clear()
    expect_blocked("os.fork", os.fork)
    expect_blocked("os.forkpty", os.forkpty)
    expect_blocked("os.exec", lambda: os.execv("/bin/true", ["true"]))
    expect_blocked("os.exec", lambda: os.execve("/bin/true", ["true"], {"A": "1"}))
    expect_blocked("os.posix_spawn", lambda: os.posix_spawn("/bin/true", ["true"], {"A": "1"}))
    expect_blocked("os.posix_spawn", lambda: os.posix_spawnp("true", ["true"], {"A": "1"}))

    # Also verify exact args via non-blocking check + raise
    seen_proc = []

    def check_proc(e, a):
        if e in ("os.fork", "os.forkpty", "os.exec", "os.posix_spawn"):
            seen_proc.append((e, a))
            raise ValueError("stop_proc")

    sys.addaudithook(check_proc)
    for fn in (
        os.fork,
        os.forkpty,
        lambda: os.execv("/bin/true", ["true"]),
        lambda: os.execve("/bin/true", ["true"], {"A": "1"}),
        lambda: os.posix_spawn("/bin/true", ["true"], {"A": "1"}),
        lambda: os.posix_spawnp("true", ["true"], {"A": "1"}),
    ):
        try:
            fn()
            assert False
        except ValueError as exc:
            assert str(exc) == "stop_proc"
    assert seen_proc == [
        ("os.fork", ()),
        ("os.forkpty", ()),
        ("os.exec", ("/bin/true", ["true"], None)),
        ("os.exec", ("/bin/true", ["true"], {"A": "1"})),
        ("os.posix_spawn", ("/bin/true", ["true"], {"A": "1"})),
        ("os.posix_spawn", ("true", ["true"], {"A": "1"})),
    ], seen_proc
    print("fork/exec/spawn ok")

    # 8. Blocking actually prevents syscall
    expect_blocked("os.mkdir", lambda: os.mkdir(os.path.join(d, "never_created")))
    assert not os.path.exists(os.path.join(d, "never_created"))
    expect_blocked("os.remove", lambda: os.remove(p))
    assert os.path.exists(p)
    print("blocking ok")

print("ALL OK")
