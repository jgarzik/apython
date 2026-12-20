# set_inheritable() with no standard descriptors open, raise_signal() to the
# calling thread alone, and what an errno or a wait status is reported as.
import os
import signal
import subprocess
import sys
import tempfile
import threading

child = """
import os
fd = os.open('/dev/null', os.O_RDONLY)
for i in range(3):
    os.close(i)
out = []
for want in (1, 0, -1, True, False):
    try:
        os.set_inheritable(fd, want)
        out.append(os.get_inheritable(fd))
    except OSError as e:
        out.append(e.errno)
os.write(%d, repr(out).encode())
"""
r, w = os.pipe()
subprocess.run([sys.executable, "-c", child % w], pass_fds=[w])
os.close(w)
print(os.read(r, 100))

# Blocked in the thread that raises it, the signal waits for that thread.
seen = []
signal.signal(signal.SIGUSR1, lambda *a: seen.append(threading.current_thread().name))


def thread():
    signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGUSR1])
    signal.raise_signal(signal.SIGUSR1)
    print(signal.SIGUSR1 in signal.sigpending(), seen)
    print(signal.sigwait([signal.SIGUSR1]) == signal.SIGUSR1, seen)


t = threading.Thread(target=thread)
t.start()
t.join()
signal.raise_signal(signal.SIGUSR1)
print(seen)

for call in (lambda: signal.raise_signal(-1), lambda: signal.raise_signal(65), lambda: signal.raise_signal(0),
             lambda: signal.raise_signal(2**31), lambda: signal.raise_signal("a"),
             lambda: os.mknod(tempfile.gettempdir() + "/no/such/place"), lambda: os.mknod("/")):
    try:
        print(call())
    except Exception as e:
        print(type(e).__name__, e, getattr(e, "filename", None))

for status in (0, 256, 255 << 8, 1, 9, 0x8b, -1, 0x7f, 0x137f, 0xffff, 0x80, -256, 2**31 - 1, -2**31, 2**31):
    try:
        print(status, os.waitstatus_to_exitcode(status))
    except Exception as e:
        print(status, type(e).__name__, e)
