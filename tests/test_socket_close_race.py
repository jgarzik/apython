"""Regression test for concurrent socket.close()/detach() race."""
import socket
import sys
import threading


def test_concurrent_socket_close_no_ebadf():
    errors = []
    for _ in range(50):
        socks = [socket.socket(socket.AF_INET, socket.SOCK_STREAM) for _ in range(20)]
        barrier = threading.Barrier(4)

        def closer():
            barrier.wait()
            for s in socks:
                try:
                    s.close()
                except Exception as e:
                    errors.append(e)

        threads = [threading.Thread(target=closer) for _ in range(4)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        for s in socks:
            assert s.fileno() == -1
    assert not errors, f"concurrent close raised: {errors[:5]}"


if __name__ == "__main__":
    test_concurrent_socket_close_no_ebadf()
    print("PASS test_concurrent_socket_close_no_ebadf")
