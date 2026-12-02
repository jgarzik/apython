"""Regression tests for STW safepoint detach on blocking open, fsync, and codecs.

If a worker thread blocks in os.open()/open() on a FIFO without detaching
from the free-threaded runtime, a concurrent gc.collect() STW pause stalls
forever (deadlock).  If zlib/bz2/lzma compress/decompress do not detach,
STW pauses wait for the entire native codec pass to finish.
"""

import bz2
import gc
import lzma
import os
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


test_fifo_os_open_detach()
test_fifo_builtin_open_detach()
test_fifo_openat_detach()
test_fsync_and_codecs_concurrent_gc()
print("STW_DETACH_OK")
