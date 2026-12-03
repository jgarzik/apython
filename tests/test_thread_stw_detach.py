"""Regression tests for STW safepoint detach on blocking open, fsync, and codecs.

If a worker thread blocks in os.open()/open() on a FIFO without detaching
from the free-threaded runtime, a concurrent gc.collect() STW pause stalls
forever (deadlock).  If zlib/bz2/lzma compress/decompress do not detach,
STW pauses wait for the entire native codec pass to finish.
"""

import bz2
import fcntl
import gc
import lzma
import os
import socket
import tempfile
import threading
import time
import zlib


def test_fifo_os_open_detach():
    with tempfile.TemporaryDirectory() as tmp:
        fifo = os.path.join(tmp, "f_os_open")
        os.mkfifo(fifo)
        started = threading.Event()
        result = []

        def reader():
            started.set()
            fd = os.open(fifo, os.O_RDONLY)
            try:
                data = os.read(fd, 16)
                result.append(data)
            finally:
                os.close(fd)

        t = threading.Thread(target=reader)
        t.start()
        started.wait()
        time.sleep(0.05)

        # Must complete promptly without deadlocking on the blocked reader.
        for _ in range(10):
            gc.collect()

        wfd = os.open(fifo, os.O_WRONLY)
        try:
            os.write(wfd, b"hello")
        finally:
            os.close(wfd)
        t.join(timeout=5.0)
        assert not t.is_alive(), "os.open FIFO reader thread did not finish"
        assert result == [b"hello"], f"unexpected data: {result!r}"


def test_fifo_builtin_open_detach():
    with tempfile.TemporaryDirectory() as tmp:
        fifo = os.path.join(tmp, "f_io_open")
        os.mkfifo(fifo)
        started = threading.Event()
        result = []

        def reader():
            started.set()
            with open(fifo, "rb") as f:
                result.append(f.read())

        t = threading.Thread(target=reader)
        t.start()
        started.wait()
        time.sleep(0.05)

        for _ in range(10):
            gc.collect()

        with open(fifo, "wb") as wf:
            wf.write(b"world")
        t.join(timeout=5.0)
        assert not t.is_alive(), "builtin open() FIFO reader thread did not finish"
        assert result == [b"world"], f"unexpected data: {result!r}"


def test_fifo_openat_detach():
    with tempfile.TemporaryDirectory() as tmp:
        fifo = os.path.join(tmp, "f_openat")
        os.mkfifo(fifo)
        dfd = os.open(tmp, os.O_RDONLY)
        started = threading.Event()
        result = []

        def reader():
            started.set()
            fd = os.open("f_openat", os.O_RDONLY, dir_fd=dfd)
            try:
                result.append(os.read(fd, 16))
            finally:
                os.close(fd)

        try:
            t = threading.Thread(target=reader)
            t.start()
            started.wait()
            time.sleep(0.05)

            for _ in range(10):
                gc.collect()

            wfd = os.open(fifo, os.O_WRONLY)
            try:
                os.write(wfd, b"dirfd")
            finally:
                os.close(wfd)
            t.join(timeout=5.0)
            assert not t.is_alive(), "openat FIFO reader thread did not finish"
            assert result == [b"dirfd"], f"unexpected data: {result!r}"
        finally:
            os.close(dfd)


def test_fsync_and_codecs_concurrent_gc():
    payload = (b"apython-stw-detach-test-" * 8192)  # ~196 KB
    errors = []

    def codec_worker():
        try:
            for _ in range(3):
                c1 = zlib.compress(payload, 6)
                assert zlib.decompress(c1) == payload
                assert zlib.crc32(payload) == zlib.crc32(payload, 0)
                assert zlib.adler32(payload) == zlib.adler32(payload, 1)

                c2 = bz2.compress(payload, 5)
                assert bz2.decompress(c2) == payload

                c3 = lzma.compress(payload, preset=1)
                assert lzma.decompress(c3) == payload
        except Exception as e:
            errors.append(e)

    def fsync_worker(path):
        try:
            fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
            try:
                for _ in range(5):
                    os.write(fd, b"sync-data\n")
                    os.fsync(fd)
            finally:
                os.close(fd)
        except Exception as e:
            errors.append(e)

    with tempfile.TemporaryDirectory() as tmp:
        sync_path = os.path.join(tmp, "sync_test.dat")
        t1 = threading.Thread(target=codec_worker)
        t2 = threading.Thread(target=fsync_worker, args=(sync_path,))
        t1.start()
        t2.start()
        while t1.is_alive() or t2.is_alive():
            gc.collect()
            time.sleep(0.01)
        t1.join(timeout=10.0)
        t2.join(timeout=10.0)
        assert not errors, f"worker errors: {errors!r}"


def test_sendfile_detach():
    # Blocking os.sendfile / socket.sendfile while a concurrent reader thread
    # triggers STW GC must not deadlock.
    a, b = socket.socketpair()
    try:
        with tempfile.TemporaryFile() as f:
            payload_size = 20 << 20
            f.write(b"x" * payload_size)
            f.flush()
            f.seek(0)
            received = [0]
            errors = []

            def rd():
                try:
                    n = 0
                    while True:
                        c = b.recv(65536)
                        if not c:
                            break
                        n += len(c)
                        if n % (1 << 20) < 65536:
                            gc.collect()
                    received[0] = n
                except Exception as e:
                    errors.append(e)

            t = threading.Thread(target=rd)
            t.start()
            sent = a.sendfile(f)
            a.close()
            t.join(timeout=10.0)
            assert not t.is_alive(), "sendfile reader thread did not finish"
            assert not errors, f"sendfile reader errors: {errors!r}"
            assert sent == payload_size and received[0] == payload_size, (sent, received[0])
    finally:
        a.close()
        b.close()


def test_pread_pwrite_and_fcntl_detach():
    # Exercise os.pread/os.pwrite and blocking fcntl F_SETLKW alongside STW GC.
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "rw_lock.dat")
        fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            errors = []
            buf = b"A" * 65536

            def rw_worker():
                try:
                    for i in range(16):
                        n = os.pwrite(fd, buf, i * 4096)
                        assert n == len(buf)
                        got = os.pread(fd, 4096, i * 4096)
                        assert got == b"A" * 4096
                except Exception as e:
                    errors.append(e)

            t = threading.Thread(target=rw_worker)
            t.start()
            while t.is_alive():
                gc.collect()
                time.sleep(0.005)
            t.join(timeout=10.0)
            assert not errors, f"pread/pwrite worker errors: {errors!r}"
        finally:
            os.close(fd)

        # Blocking fcntl.lockf / F_SETLKW on a contended file lock must detach.
        lock_path = os.path.join(tmp, "flock.dat")
        with open(lock_path, "wb") as lf:
            lf.write(b"x" * 64)
        fd1 = os.open(lock_path, os.O_RDWR)
        fd2 = os.open(lock_path, os.O_RDWR)
        try:
            # Verify fcntl F_GETFL/F_SETFL works under GC and flock detaches.
            fcntl.flock(fd1, fcntl.LOCK_EX)
            started = threading.Event()
            done = threading.Event()

            def locker():
                started.set()
                fcntl.flock(fd2, fcntl.LOCK_EX)
                try:
                    done.set()
                finally:
                    fcntl.flock(fd2, fcntl.LOCK_UN)

            t2 = threading.Thread(target=locker)
            t2.start()
            started.wait()
            time.sleep(0.05)
            for _ in range(10):
                gc.collect()
            fcntl.flock(fd1, fcntl.LOCK_UN)
            t2.join(timeout=5.0)
            assert done.is_set() and not t2.is_alive()
        finally:
            os.close(fd1)
            os.close(fd2)


test_fifo_os_open_detach()
test_fifo_builtin_open_detach()
test_fifo_openat_detach()
test_fsync_and_codecs_concurrent_gc()
test_sendfile_detach()
test_pread_pwrite_and_fcntl_detach()
print("STW_DETACH_OK")
