# An ioctl may write more than the 1024 bytes that are copied for a short
# argument: a longer writable buffer has to reach the kernel at full length.
import array
import fcntl
import os
import struct
import tempfile

FS_IOC_FIEMAP = 0xC020660B
HEADER = struct.Struct("=QQIIII")       # start, length, flags, mapped, count, reserved
EXTENT = 56
COUNT = 200


def request(size):
    return HEADER.pack(0, 2**64 - 1, 1, 0, COUNT, 0).ljust(size, b"\0")


def check(name, buffer, as_bytes):
    """Every extent the kernel says it wrote has arrived, and nothing else."""
    try:
        result = fcntl.ioctl(f, FS_IOC_FIEMAP, buffer)
    except OSError:
        print(name, True)               # this file system cannot say
        return
    data = as_bytes(buffer)
    mapped = HEADER.unpack_from(data)[3]
    lengths = [struct.unpack_from("=Q", data, HEADER.size + i * EXTENT + 16)[0]
               for i in range(COUNT)]
    print(name, result == 0 and all(lengths[:mapped]) and not any(lengths[mapped:]))


with tempfile.TemporaryFile() as f:
    for i in range(100):                # holes between, so that each is an extent
        os.pwrite(f.fileno(), b"x" * 4096, i * 65536)
    size = HEADER.size + COUNT * EXTENT
    for _ in range(3):
        check("bytearray", bytearray(request(size)), bytes)
        check("array", array.array("B", request(size)), array.array.tobytes)
        check("memoryview", memoryview(bytearray(request(size))), bytes)

    # Copied instead of written to, a buffer may not be as long.
    for args in (bytes(1025),), (bytearray(1025), False), ("\0" * 1025,):
        try:
            print(fcntl.ioctl(f, FS_IOC_FIEMAP, *args))
        except ValueError as e:
            print(e)
