"""Regression tests for GC private-dict traversal, signal shutdown/sigmask,
_thread._local cycle collection, socket.connect_ex timeout, and SSL callbacks.
"""
import errno
import functools
import gc
import io
import os
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import _thread
import warnings
import weakref


def test_fileio_private_dict_cycle_gc():
    p = tempfile.mktemp()
    try:
        with warnings.catch_warnings(record=True) as w:
            warnings.simplefilter("always", ResourceWarning)
            f = io.FileIO(p, "wb")
            f.write(b"abcxxx")
            f.f = f
            wr = weakref.ref(f)
            del f
            gc.collect()
        assert wr() is None, f"FileIO cycle leaked: {wr()}"
        assert any(issubclass(x.category, ResourceWarning) for x in w), (
            f"expected ResourceWarning, got {w}"
        )
        with open(p, "rb") as rf:
            assert rf.read() == b"abcxxx"
    finally:
        if os.path.exists(p):
            os.unlink(p)


def test_bytesio_exc_partial_private_dict_cycle_gc():
    b = io.BytesIO(b"hi")
    b.self_ref = b
    wb = weakref.ref(b)
    del b

    class MyErr(ValueError):
        pass

    e = MyErr("cycle")
    e.self_ref = e
    we = weakref.ref(e)
    del e

    p = functools.partial(int, "10")
    p.self_ref = p
    wp = weakref.ref(p)
    del p

    gc.collect()
    assert wb() is None, f"BytesIO cycle leaked: {wb()}"
    assert we() is None, f"Exception cycle leaked: {we()}"
    assert wp() is None, f"partial cycle leaked: {wp()}"


def test_pthread_sigmask_big_int_value_error():
    try:
        signal.pthread_sigmask(signal.SIG_BLOCK, [1 << 1000])
    except ValueError:
        pass
    except OverflowError as e:
        raise AssertionError(f"expected ValueError, got OverflowError: {e}")
    else:
        raise AssertionError("expected ValueError for signal 1<<1000")

    try:
        signal.pthread_sigmask(signal.SIG_BLOCK, [-(1 << 1000)])
    except ValueError:
        pass
    except OverflowError as e:
        raise AssertionError(f"expected ValueError, got OverflowError: {e}")
    else:
        raise AssertionError("expected ValueError for signal -(1<<1000)")


def test_interrupt_main_in_shutdown_del():
    code = (
        "import _thread\n"
        "class Foo:\n"
        "    def __del__(self):\n"
        "        _thread.interrupt_main()\n"
        "x = Foo()\n"
    )
    proc = subprocess.run(
        [sys.executable, "-c", code],
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert proc.returncode == 0, f"rc={proc.returncode} stderr={proc.stderr!r}"
    assert "OSError: Signal 2 ignored due to race condition" in proc.stderr, (
        f"missing race condition OSError in stderr: {proc.stderr!r}"
    )


def test_thread_local_cycle_collection():
    class X:
        pass

    x = X()
    x.local = _thread._local()
    x.local.x = x
    wr = weakref.ref(x)
    del x
    gc.collect()
    assert wr() is None, f"_thread._local cycle leaked: {wr()}"

    # Also verify per-thread data is freed when a worker thread exits.
    loc = _thread._local()
    wr_holder = []

    def worker():
        obj = X()
        loc.v = obj
        wr_holder.append(weakref.ref(obj))

    t = threading.Thread(target=worker)
    t.start()
    t.join()
    gc.collect()
    assert wr_holder[0]() is None, f"worker thread-local data leaked: {wr_holder[0]()}"


def test_connect_ex_timeout_returns_eagain():
    # Use a listening socket with backlog 0 / or connect to TEST-NET-1 (192.0.2.1)
    # or check a non-blocking vs timed-out connect_ex using a fake _c wrapper.
    import _socket

    old_c = _socket._c

    class _FakeC:
        def __getattr__(self, name):
            return getattr(old_c, name)

        def connect_ex(self, fd, addr):
            return errno.EINPROGRESS

    class _TimedOutSock(socket.socket):
        def _wait(self, writing):
            raise TimeoutError("timed out")

    s = _TimedOutSock(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.settimeout(0.001)
        _socket._c = _FakeC()
        try:
            rc = s.connect_ex(("127.0.0.1", 1))
        finally:
            _socket._c = old_c
        assert rc in (errno.EAGAIN, errno.EWOULDBLOCK), (
            f"expected EAGAIN/EWOULDBLOCK, got {rc}"
        )
    finally:
        s.close()


def test_ssl_sni_callback_wrong_return_type():
    import _ssl

    errors = []
    old_hook = sys.unraisablehook

    def capture(args):
        errors.append(args.exc_type)

    class _FakeCtx:
        def _sni_cb(self, sock, name, ctx):
            return "not an int"

    class _FakeSSL:
        def __init__(self):
            self._h = 0
            self._ctx = _FakeCtx()
            self._owner = None
            self._socket = None

    old_get = _ssl._c.SSL_client_hello_get0_ext
    old_set = _ssl._c.SSL_set_ex_data
    verdicts = []
    try:
        sys.unraisablehook = capture
        _ssl._c.SSL_client_hello_get0_ext = lambda h, ext: None
        _ssl._c.SSL_set_ex_data = lambda h, idx, val: verdicts.append(val)
        fake = _FakeSSL()
        _ssl._SSLSocket._run_sni_callback(fake)
    finally:
        sys.unraisablehook = old_hook
        _ssl._c.SSL_client_hello_get0_ext = old_get
        _ssl._c.SSL_set_ex_data = old_set

    assert errors == [TypeError], f"expected [TypeError], got {errors}"


def test_ssl_msg_callback_hooks_openssl():
    import _ssl

    ctx = _ssl._SSLContext(_ssl.PROTOCOL_TLS_CLIENT)
    assert ctx._msg_callback is None
    events = []
    cb = lambda *a: events.append(a)
    ctx._msg_callback = cb
    assert ctx._msg_callback is cb
    assert hasattr(_ssl._c, "msg_drain"), "_sslcore missing msg_drain"
    assert hasattr(_ssl._c, "SSL_CTX_set_msg_callback"), (
        "_sslcore missing SSL_CTX_set_msg_callback"
    )
    ctx._msg_callback = None
    assert ctx._msg_callback is None


if __name__ == "__main__":
    tests = [
        test_fileio_private_dict_cycle_gc,
        test_bytesio_exc_partial_private_dict_cycle_gc,
        test_pthread_sigmask_big_int_value_error,
        test_interrupt_main_in_shutdown_del,
        test_thread_local_cycle_collection,
        test_connect_ex_timeout_returns_eagain,
        test_ssl_sni_callback_wrong_return_type,
        test_ssl_msg_callback_hooks_openssl,
    ]
    failed = 0
    for fn in tests:
        try:
            fn()
            print(f"PASS {fn.__name__}")
        except Exception as e:
            print(f"FAIL {fn.__name__}: {type(e).__name__}: {e}")
            failed += 1
    sys.exit(1 if failed else 0)
