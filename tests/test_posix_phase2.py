"""Differential tests for Phase 2 posix and _posixsubprocess additions."""
import os
import posix
import signal
import stat
import subprocess
import sys
import tempfile

# 1. Process / user / group IDs
assert posix.getpgid(0) == posix.getpgrp()
ruid, euid, suid = posix.getresuid()
rgid, egid, sgid = posix.getresgid()
assert ruid == posix.getuid() and euid == posix.geteuid()
assert rgid == posix.getgid() and egid == posix.getegid()
# Setting to current values is allowed without privilege
posix.setresuid(-1, -1, -1)
posix.setresgid(-1, -1, -1)
posix.setreuid(-1, -1)
posix.setregid(-1, -1)
posix.seteuid(euid)
posix.setegid(egid)

import pwd
user_name = pwd.getpwuid(ruid).pw_name
gl = posix.getgrouplist(user_name, rgid)
assert isinstance(gl, list) and rgid in gl
print("ids_ok")

# 2. Scheduler API
sp = posix.sched_param(0)
assert sp.sched_priority == 0 and len(sp) == 1
pol = posix.sched_getscheduler(0)
assert pol == posix.SCHED_OTHER
pmin = posix.sched_get_priority_min(pol)
pmax = posix.sched_get_priority_max(pol)
assert pmin <= 0 <= pmax
cur_param = posix.sched_getparam(0)
assert isinstance(cur_param, posix.sched_param)
posix.sched_setparam(0, cur_param)
posix.sched_setscheduler(0, pol, cur_param)
posix.sched_yield()
aff = posix.sched_getaffinity(0)
assert isinstance(aff, set) and len(aff) >= 1
posix.sched_setaffinity(0, aff)
print("sched_ok")

# 3. posix_spawn & posix_spawnp
rfd, wfd = posix.pipe()
try:
    pid = posix.posix_spawn(
        sys.executable,
        [sys.executable, "-c", "import os; os.write(1, b'spawn_hi')"],
        os.environ,
        file_actions=[(posix.POSIX_SPAWN_DUP2, wfd, 1), (posix.POSIX_SPAWN_CLOSE, rfd)],
        resetids=False,
    )
    posix.close(wfd)
    wfd = -1
    _, status = posix.waitpid(pid, 0)
    assert posix.waitstatus_to_exitcode(status) == 0
    assert posix.read(rfd, 64) == b"spawn_hi"
finally:
    if wfd >= 0:
        posix.close(wfd)
    posix.close(rfd)

pid = posix.posix_spawnp("true", ["true"], os.environ)
wr = posix.waitid(posix.P_PID, pid, posix.WEXITED)
assert isinstance(wr, posix.waitid_result)
assert wr.si_pid == pid and wr.si_code == posix.CLD_EXITED and wr.si_status == 0
print("spawn_waitid_ok")

# 4. openpty / forkpty
mfd, sfd = posix.openpty()
try:
    posix.write(mfd, b"abc\n")
    assert posix.read(sfd, 16) == b"abc\n"
finally:
    posix.close(mfd)
    posix.close(sfd)

pid, mfd = posix.forkpty()
if pid == 0:
    posix.write(1, b"pty_child")
    posix._exit(0)
else:
    chunks = []
    while True:
        try:
            c = posix.read(mfd, 64)
            if not c:
                break
            chunks.append(c)
        except OSError:
            break
    posix.close(mfd)
    _, st = posix.waitpid(pid, 0)
    assert posix.waitstatus_to_exitcode(st) == 0
    assert b"pty_child" in b"".join(chunks)
print("pty_ok")

# 5. getrandom, eventfd, memfd_create, pipe2, makedev/major/minor, confstr/fpathconf
rnd = posix.getrandom(16, 0)
assert isinstance(rnd, bytes) and len(rnd) == 16

efd = posix.eventfd(3, posix.EFD_NONBLOCK | posix.EFD_CLOEXEC)
try:
    assert posix.eventfd_read(efd) == 3
    posix.eventfd_write(efd, 5)
    assert posix.eventfd_read(efd) == 5
finally:
    posix.close(efd)

mfd = posix.memfd_create("ap_test_memfd", posix.MFD_CLOEXEC)
try:
    posix.write(mfd, b"hello world")
    posix.lseek(mfd, 0, os.SEEK_SET)
    b1 = bytearray(5)
    b2 = bytearray(6)
    assert posix.readv(mfd, [b1, b2]) == 11
    assert bytes(b1) == b"hello" and bytes(b2) == b" world"
    assert posix.preadv(mfd, [b1], 6) == 5
    assert bytes(b1) == b"world"
    assert posix.pwritev(mfd, [b"THERE"], 6) == 5
    posix.lseek(mfd, 0, os.SEEK_SET)
    assert posix.read(mfd, 32) == b"hello THERE"
    posix.posix_fadvise(mfd, 0, 0, posix.POSIX_FADV_NORMAL)
    posix.posix_fallocate(mfd, 0, 64)
    assert posix.fstat(mfd).st_size == 64
    posix.lockf(mfd, posix.F_TLOCK, 0)
    posix.lockf(mfd, posix.F_ULOCK, 0)
finally:
    posix.close(mfd)

r2, w2 = posix.pipe2(posix.O_NONBLOCK | posix.O_CLOEXEC)
try:
    assert not posix.get_inheritable(r2)
    assert not posix.get_blocking(r2)
    posix.write(w2, b"pipe2")
    assert posix.read(r2, 16) == b"pipe2"
finally:
    posix.close(r2)
    posix.close(w2)

dev = posix.makedev(8, 1)
assert posix.major(dev) == 8 and posix.minor(dev) == 1
assert isinstance(posix.confstr("CS_PATH"), str) and len(posix.confstr("CS_PATH")) > 0
print("syscalls_ok")

# 6. splice, copy_file_range, mkfifo, wait3/wait4
with tempfile.TemporaryDirectory() as td:
    p1 = os.path.join(td, "src")
    p2 = os.path.join(td, "dst")
    with open(p1, "wb") as f:
        f.write(b"0123456789abcdef")
    fd1 = posix.open(p1, posix.O_RDONLY)
    fd2 = posix.open(p2, posix.O_WRONLY | posix.O_CREAT | posix.O_TRUNC, 0o600)
    try:
        n = posix.copy_file_range(fd1, fd2, 16)
        assert n == 16
    finally:
        posix.close(fd1)
        posix.close(fd2)
    assert open(p2, "rb").read() == b"0123456789abcdef"

    pr, pw = posix.pipe()
    fd1 = posix.open(p1, posix.O_RDONLY)
    try:
        assert posix.splice(fd1, pw, 6, offset_src=4) == 6
        assert posix.read(pr, 16) == b"456789"
    finally:
        posix.close(fd1)
        posix.close(pr)
        posix.close(pw)

    fifo = os.path.join(td, "myfifo")
    posix.mkfifo(fifo)
    assert stat.S_ISFIFO(posix.stat(fifo).st_mode)

pid = posix.fork()
if pid == 0:
    posix._exit(7)
wpid, wst, rusage = posix.wait4(pid, 0)
assert wpid == pid and posix.waitstatus_to_exitcode(wst) == 7
assert len(rusage) == 16
print("splice_copy_wait4_ok")

# 7. subprocess umask= and process_group=
out = subprocess.check_output(
    [sys.executable, "-c", "import os; u = os.umask(0); print(oct(u))"],
    umask=0o077,
    text=True,
).strip()
assert out == "0o77", out

out2 = subprocess.check_output(
    [sys.executable, "-c", "import os; print(os.getpid() == os.getpgrp())"],
    process_group=0,
    text=True,
).strip()
assert out2 == "True", out2
print("subprocess_phase2_ok")
