"""Parity tests for _hashlib OpenSSL digests, sys._framework/getunicodeinternedsize, and socket.recv_into pinning."""

import _hashlib
import hashlib
import socket
import sys
import threading
import time


def test_hashlib_openssl_algorithms():
    # OpenSSL 3 default provider includes these beyond algorithms_guaranteed
    for name in ("ripemd160", "sha512_224", "sha512_256", "sm3", "md5-sha1"):
        assert name in _hashlib.openssl_md_meth_names, name
        assert name in hashlib.algorithms_available, name

    assert hashlib.new("ripemd160", b"abc").hexdigest() == "8eb208f7e05d987a9b044a8e98c6b087f15a0bfc"
    assert hashlib.new("sha512_224", b"abc").hexdigest() == "4634270f707b6a54daae7530460842e20e37ed265ceee9a43e8924aa"
    assert hashlib.new("sha512_256", b"abc").hexdigest() == "53048e2681941ef99b2e29b76b4c7dabe4c2d0c634fc6d46e0e2f13107e7af23"
    assert hashlib.new("sm3", b"abc").hexdigest() == "66c7f0f462eeedd9d1f2d46bdc10e4e24167c4875cf2f7a2297da02b8f4ba8e0"
    assert hashlib.new("md5-sha1", b"abc").digest_size == 36

    # Name normalization on OpenSSL aliases and uppercase names
    for alias, expected in [
        ("SHA256", "sha256"),
        ("SHA512_256", "sha512_256"),
        ("sha512-256", "sha512_256"),
        ("RIPEMD160", "ripemd160"),
        ("SM3", "sm3"),
        ("MD5-SHA1", "md5-sha1"),
        ("sha3-256", "sha3_256"),
    ]:
        h = hashlib.new(alias, b"abc")
        assert h.name == expected, (alias, h.name, expected)

    # Non-default-provider algorithm rejected cleanly
    try:
        hashlib.new("md4")
        raise AssertionError("expected ValueError for md4")
    except ValueError:
        pass

    # Only the 12 standard openssl_* constructors are bound on _hashlib
    ctors = sorted(k for k in dir(_hashlib) if k.startswith("openssl_") and k != "openssl_md_meth_names")
    assert ctors == [
        "openssl_md5", "openssl_sha1", "openssl_sha224", "openssl_sha256",
        "openssl_sha384", "openssl_sha3_224", "openssl_sha3_256",
        "openssl_sha3_384", "openssl_sha3_512", "openssl_sha512",
        "openssl_shake_128", "openssl_shake_256",
    ], ctors


def test_sys_framework_and_interned_size():
    assert sys._framework == ""
    n0 = sys.getunicodeinternedsize()
    assert isinstance(n0, int) and n0 > 0
    if sys.version_info >= (3, 12, 12):
        n_imm = sys.getunicodeinternedsize(_only_immortal=True)
        assert isinstance(n_imm, int) and 0 <= n_imm <= n0
    s = sys.intern("apython_unique_intern_probe_" + str(987654321))
    n1 = sys.getunicodeinternedsize()
    assert n1 == n0 + 1, (n0, n1)
    assert sys.intern(s) is s


def test_socket_recv_into_pins_buffer_across_timeout_wait():
    s1, s2 = socket.socketpair()
    try:
        s1.settimeout(2.0)
        ba = bytearray(16)
        started = threading.Event()
        result = []

        def worker():
            started.set()
            result.append(s1.recv_into(ba, 5))

        t = threading.Thread(target=worker)
        t.start()
        started.wait(2.0)
        # Wait until worker is inside recv_into waiting on poll
        deadline = time.monotonic() + 1.0
        saw_buffer_error = False
        while time.monotonic() < deadline:
            try:
                # Grow without shrinking below 16 so worker's recv_into(ba, 5)
                # never observes a transiently empty buffer.
                ba.append(0)
            except BufferError:
                saw_buffer_error = True
                break
            time.sleep(0.005)
        s2.sendall(b"hello")
        t.join(2.0)
        assert saw_buffer_error, "expected BufferError while recv_into is waiting"
        assert result == [5], result
        assert bytes(ba[:5]) == b"hello"
    finally:
        s1.close()
        s2.close()


test_hashlib_openssl_algorithms()
test_sys_framework_and_interned_size()
test_socket_recv_into_pins_buffer_across_timeout_wait()
print("OK")
