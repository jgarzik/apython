# os.closerange() and subprocess's close_fds on a kernel without close_range().
# A seccomp filter makes the call answer ENOSYS, as Linux before 5.9 does.
import ctypes
import os
import struct
import subprocess

SYS_close_range = 436


def deny():
    # load the call's number; if it is close_range, ENOSYS; else allow
    code = b"".join(struct.pack("HBBI", *i) for i in (
        (0x20, 0, 0, 0),
        (0x15, 0, 1, SYS_close_range),
        (0x06, 0, 0, 0x00050000 | 38),
        (0x06, 0, 0, 0x7FFF0000)))
    buf = ctypes.create_string_buffer(code, len(code))
    prog = struct.pack("HxxxxxxQ", len(code) // 8, ctypes.addressof(buf))
    libc = ctypes.CDLL(None, use_errno=True)
    prctl = libc.prctl
    prctl.argtypes = [ctypes.c_int, ctypes.c_ulong, ctypes.c_char_p,
                      ctypes.c_ulong, ctypes.c_ulong]
    assert prctl(38, 1, None, 0, 0) == 0        # PR_SET_NO_NEW_PRIVS
    assert prctl(22, 2, prog, 0, 0) == 0, ctypes.get_errno()  # PR_SET_SECCOMP


def is_open(fd):
    try:
        os.fstat(fd)
    except OSError:
        return False
    return True


deny()
fds = [os.open("/dev/null", os.O_RDONLY) for _ in range(6)]
os.closerange(fds[1], fds[4])
print([is_open(fd) for fd in fds])
os.closerange(fds[4], 4096)
print([is_open(fd) for fd in fds])

r, w = os.pipe()
extra = os.dup(w)
os.set_inheritable(extra, True)
kept = os.dup(w)
script = "for fd in %d %d; do [ -e /proc/self/fd/$fd ] && echo open || echo closed; done" % (extra, kept)
print(subprocess.run(["/bin/sh", "-c", script], pass_fds=(kept,),
                     capture_output=True, text=True).stdout.split())
