# flush() in one thread must not make tell() fail in another: nobody calls
# next() here, so telling is never disabled.
import os
import tempfile
import threading

fd, path = tempfile.mkstemp()
os.close(fd)
errors = []
f = open(path, "w+", encoding="utf-8")
f.write("hello\n")
start = threading.Barrier(4)
done = threading.Event()


def flusher():
    start.wait()
    while not done.is_set():
        f.flush()


def teller():
    start.wait()
    try:
        for _ in range(40000):
            if f.tell() != 6:
                errors.append("position")
                return
    except OSError as e:
        errors.append(str(e))


flushers = [threading.Thread(target=flusher) for _ in range(2)]
tellers = [threading.Thread(target=teller) for _ in range(2)]
for t in flushers + tellers:
    t.start()
for t in tellers:
    t.join()
done.set()
for t in flushers:
    t.join()
print("errors", sorted(set(errors)))

# next() still disables tell(), and reaching the end enables it again.
f.seek(0)
next(f)
try:
    f.tell()
except OSError as e:
    print(e)
print(list(f), f.tell())
f.close()
os.unlink(path)
