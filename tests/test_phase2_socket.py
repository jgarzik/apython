"""Differential tests for AF_CAN, AF_ALG, AF_QIPCRTR, and socket validation."""

import _socket
import hashlib
import socket


def test_af_alg_sha256():
    try:
        algo = socket.socket(socket.AF_ALG, socket.SOCK_SEQPACKET, 0)
    except OSError:
        print("af_alg skipped")
        return
    with algo:
        algo.bind(("hash", "sha256"))
        op, _ = algo.accept()
        with op:
            op.sendall(b"hello world")
            digest = op.recv(32)
        assert digest == hashlib.sha256(b"hello world").digest()
        try:
            algo.bind(("t" * 14, "name"))
            assert False
        except ValueError as e:
            assert "type too long" in str(e)
        try:
            algo.bind(("type", "n" * 64))
            assert False
        except ValueError as e:
            assert "name too long" in str(e)
    print("af_alg ok")


def test_af_can_validation():
    try:
        s = socket.socket(socket.AF_CAN, socket.SOCK_RAW, socket.CAN_RAW)
    except OSError:
        print("af_can skipped")
        return
    with s:
        s.bind(("",))
        assert s.getsockname() == ("",)
        try:
            s.bind(("x" * 100,))
            assert False
        except OSError as e:
            assert "interface name too long" in str(e)
    print("af_can ok")


def test_socket_validation():
    try:
        _socket.socket.foo = 1
        assert False
    except TypeError as e:
        assert "immutable" in str(e)
    for bad in (-1, -42):
        try:
            socket.socket(socket.AF_INET, socket.SOCK_STREAM, fileno=bad)
            assert False
        except ValueError as e:
            assert "negative file descriptor" in str(e)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.bind(("127.0.0.1", 0))
        addr = s.getsockname()
        try:
            s.sendto("nope", addr)
            assert False
        except TypeError as e:
            assert str(e) == "a bytes-like object is required, not 'str'"
        try:
            s.sendto(b"hi")
            assert False
        except TypeError as e:
            assert "(1 given)" in str(e)
    print("socket_validation ok")


test_af_alg_sha256()
test_af_can_validation()
test_socket_validation()
