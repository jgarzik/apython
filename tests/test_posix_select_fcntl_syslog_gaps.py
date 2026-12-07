import fcntl
import os
import posix
import select
import syslog
import tempfile
import threading
import time
import warnings

# 1. os.wait3 / wait4 WNOHANG initializes rusage to zero
pid = os.fork()
if pid == 0:
    time.sleep(0.15)
    os._exit(0)
else:
    rpid, status, ru = os.wait3(os.WNOHANG)
    os.waitpid(pid, 0)
    print("wait3 WNOHANG zeroed:", rpid == 0, sum(ru) == 0)

# 2. OSError.filename preserves original str with surrogates
bad_str = "nonexistent_apython_\udcff_path"
try:
    os.chdir(bad_str)
except FileNotFoundError as e:
    print("chdir filename is orig str:", e.filename is bad_str)

# 3. scandir unclosed emits ResourceWarning; exhausted does not
with tempfile.TemporaryDirectory() as td:
    with open(os.path.join(td, "a"), "w") as f:
        f.write("x")
    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always")
        it = os.scandir(td)
        del it
        print("scandir unclosed warn:", len(w) == 1 and issubclass(w[0].category, ResourceWarning))
    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always")
        it = os.scandir(td)
        list(it)
        del it
        print("scandir exhausted warn:", len(w))

# 4. os.__all__ has no duplicate SEEK_*
print("os.__all__ SEEK counts:", [os.__all__.count(k) for k in ("SEEK_SET", "SEEK_CUR", "SEEK_END")])
print("posix has SEEK_END:", hasattr(posix, "SEEK_END"))

# 5. select.epoll validation & PEP 446 non-inheritable fd
ep = select.epoll()
print("epoll inheritable:", os.get_inheritable(ep.fileno()))
ep.close()

for arg in ("foo", None, (), ["foo"], {}):
    try:
        select.epoll(arg)
        print("epoll bad type: NO ERROR", type(arg).__name__)
    except TypeError:
        print("epoll bad type: TypeError", type(arg).__name__)

for arg in (0, -2):
    try:
        select.epoll(arg)
        print("epoll bad val: NO ERROR", arg)
    except ValueError:
        print("epoll bad val: ValueError", arg)

try:
    select.epoll(flags=12356)
    print("epoll bad flags: NO ERROR")
except OSError:
    print("epoll bad flags: OSError")

# 6. select.poll validation & concurrent poll detection
p = select.poll()
for fn_name, args, exc in [
    ("register -1", (0, -1), ValueError),
    ("register 1<<16", (0, 1 << 16), OverflowError),
    ("modify -1", (0, -1), ValueError),
    ("modify 1<<16", (0, 1 << 16), OverflowError),
]:
    if fn_name.startswith("modify"):
        p.register(0, select.POLLIN)
    try:
        getattr(p, fn_name.split()[0])(*args)
        print("poll check: NO ERROR", fn_name)
    except exc:
        print("poll check:", exc.__name__, fn_name)

r_fd, w_fd = os.pipe()
try:
    p2 = select.poll()
    p2.register(r_fd, select.POLLIN)
    started = threading.Event()
    def _waiter():
        started.set()
        p2.poll(300)
    t = threading.Thread(target=_waiter)
    t.start()
    started.wait()
    time.sleep(0.05)
    try:
        p2.poll(10)
        print("poll concurrent: NO ERROR")
    except RuntimeError:
        print("poll concurrent: RuntimeError")
    t.join()
finally:
    os.close(r_fd)
    os.close(w_fd)

# 7. fcntl & flock reject negative fd with ValueError
for label, fn in [
    ("fcntl -1", lambda: fcntl.fcntl(-1, fcntl.F_SETFL, os.O_NONBLOCK)),
    ("flock -1", lambda: fcntl.flock(-1, fcntl.LOCK_SH)),
]:
    try:
        fn()
        print(label, "NO ERROR")
    except ValueError:
        print(label, "ValueError")

# 8. syslog.openlog rejects lone surrogates with UnicodeEncodeError
try:
    syslog.openlog("\ud800")
    print("syslog surrogate: NO ERROR")
except UnicodeEncodeError:
    print("syslog surrogate: UnicodeEncodeError")
