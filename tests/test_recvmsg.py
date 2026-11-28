"""Tests for socket.recvmsg, socket.recvmsg_into, SCM_RIGHTS, and CMSG helpers."""

import array
import os
import socket


def test_basic_recvmsg():
    a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        n = a.sendmsg([b"hel", b"lo ", b"world"])
        assert n == 11
        data, anc, flags, addr = b.recvmsg(64)
        assert data == b"hello world"
        assert anc == []
        assert isinstance(flags, int)
        assert addr is None
    finally:
        a.close()
        b.close()


def test_recvmsg_into_scatter_and_array():
    a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        a.sendmsg([b"abcdefghij"])
        b1 = bytearray(4)
        b2 = memoryview(bytearray(6))
        n, anc, flags, addr = b.recvmsg_into([b1, b2])
        assert n == 10
        assert bytes(b1) == b"abcd"
        assert bytes(b2) == b"efghij"
        assert anc == [] and addr is None

        # Writable tp_as_buffer exporter: array.array
        a.sendmsg([b"\x01\x00\x00\x00\x02\x00\x00\x00"])
        arr = array.array("i", [0, 0])
        n2, anc2, _, _ = b.recvmsg_into([arr])
        assert n2 == 8
        assert list(arr) == [1, 2]
        assert anc2 == []
    finally:
        a.close()
        b.close()


def test_scm_rights_fd_passing():
    a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    r, w = os.pipe()
    got_fd = -1
    try:
        os.write(w, b"passed-over-unix")
        fds_out = array.array("i", [r])
        sent = a.sendmsg([b"X"], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, fds_out)])
        assert sent == 1
        data, anc, flags, addr = b.recvmsg(16, socket.CMSG_SPACE(fds_out.itemsize))
        assert data == b"X"
        assert len(anc) == 1
        level, ctype, cdata = anc[0]
        assert level == socket.SOL_SOCKET and ctype == socket.SCM_RIGHTS
        fds_in = array.array("i")
        fds_in.frombytes(cdata)
        assert len(fds_in) == 1
        got_fd = fds_in[0]
        assert os.read(got_fd, 32) == b"passed-over-unix"
    finally:
        if got_fd >= 0:
            os.close(got_fd)
        os.close(r)
        os.close(w)
        a.close()
        b.close()


def test_cmsg_and_errors():
    assert socket.CMSG_LEN(0) == 16
    assert socket.CMSG_SPACE(0) == 16
    assert socket.CMSG_SPACE(1) >= socket.CMSG_LEN(1)
    assert hasattr(socket, "MSG_CMSG_CLOEXEC")

    for fn in (socket.CMSG_LEN, socket.CMSG_SPACE):
        for bad in (-1, 1 << 31):
            try:
                fn(bad)
                raise AssertionError("expected OverflowError")
            except OverflowError:
                pass

    a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        for bad_anc in ([object()], [(0, 0)], [(0, 0, b"", 1)], [(0, 0, object())]):
            try:
                a.sendmsg([b"x"], bad_anc)
                raise AssertionError("expected TypeError")
            except TypeError:
                pass
        for call in (lambda: b.recvmsg(-1), lambda: b.recvmsg(1, -1),
                     lambda: b.recvmsg_into([], -1)):
            try:
                call()
                raise AssertionError("expected ValueError")
            except ValueError:
                pass
    finally:
        a.close()
        b.close()


if __name__ == "__main__":
    test_basic_recvmsg()
    test_recvmsg_into_scatter_and_array()
    test_scm_rights_fd_passing()
    test_cmsg_and_errors()
    print("recvmsg ok")
