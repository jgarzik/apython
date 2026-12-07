# Test PEP 475 EINTR retry on fcntl.flock, fcntl.lockf, os.open, open,
# socket.sendmsg, and socket.recvmsg.
import fcntl
import os
import signal
import socket
import tempfile
import time


def run_with_sigalrm(fn):
    hits = []
    def handler(signum, frame):
        hits.append(signum)

    old = signal.signal(signal.SIGALRM, handler)
    signal.siginterrupt(signal.SIGALRM, True)
    try:
        signal.setitimer(signal.ITIMER_REAL, 0.02, 0.02)
        res = fn()
        signal.setitimer(signal.ITIMER_REAL, 0)
        return res, len(hits)
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, old)


def _hold_lock_and_release(path, use_lockf):
    r_fd, w_fd = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(r_fd)
        f = open(path, "wb")
        if use_lockf:
            fcntl.lockf(f, fcntl.LOCK_EX)
        else:
            fcntl.flock(f, fcntl.LOCK_EX)
        os.write(w_fd, b"1")
        os.close(w_fd)
        time.sleep(0.08)
        f.close()
        os._exit(0)
    os.close(w_fd)
    os.read(r_fd, 1)
    os.close(r_fd)
    try:
        with open(path, "wb") as f:
            def acquire():
                if use_lockf:
                    fcntl.lockf(f, fcntl.LOCK_EX)
                else:
                    fcntl.flock(f, fcntl.LOCK_EX)
                return True
            ok, hits = run_with_sigalrm(acquire)
        return ok and hits >= 1
    finally:
        os.waitpid(pid, 0)


def _open_fifo_eintr(use_builtin_open):
    with tempfile.TemporaryDirectory() as d:
        fifo = os.path.join(d, "p")
        os.mkfifo(fifo)
        pid = os.fork()
        if pid == 0:
            time.sleep(0.08)
            fd = os.open(fifo, os.O_WRONLY)
            os.close(fd)
            os._exit(0)
        try:
            def do_open():
                if use_builtin_open:
                    with open(fifo, "rb"):
                        return True
                fd = os.open(fifo, os.O_RDONLY)
                os.close(fd)
                return True
            ok, hits = run_with_sigalrm(do_open)
            return ok and hits >= 1
        finally:
            os.waitpid(pid, 0)


def _recvmsg_eintr():
    s1, s2 = socket.socketpair()
    try:
        pid = os.fork()
        if pid == 0:
            s1.close()
            time.sleep(0.08)
            s2.sendmsg([b"hello"])
            s2.close()
            os._exit(0)
        s2.close()
        try:
            data, hits = run_with_sigalrm(lambda: s1.recvmsg(16)[0])
            return data == b"hello" and hits >= 1
        finally:
            os.waitpid(pid, 0)
    finally:
        s1.close()


with tempfile.NamedTemporaryFile() as tf:
    print("flock_eintr:", _hold_lock_and_release(tf.name, False))
    print("lockf_eintr:", _hold_lock_and_release(tf.name, True))
print("os_open_eintr:", _open_fifo_eintr(False))
print("open_eintr:", _open_fifo_eintr(True))
print("recvmsg_eintr:", _recvmsg_eintr())
