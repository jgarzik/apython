"""peek() answers from what is buffered, and reads only when nothing is.

Asking for more than is buffered is not a reason to read: on a pipe whose
writer is still there, that read never returns.
"""
import io
import os
import pickle


class CountingRaw(io.RawIOBase):
    def __init__(self, chunks):
        self.chunks = list(chunks)
        self.reads = 0

    def readable(self):
        return True

    def readinto(self, b):
        self.reads += 1
        if not self.chunks:
            return 0
        c = self.chunks.pop(0)
        b[:len(c)] = c
        return len(c)


raw = CountingRaw([b"abcdef", b"ghi"])
f = io.BufferedReader(raw, 64)
print(f.peek(), raw.reads)
print(f.peek(100), raw.reads)
print(f.read(4), raw.reads)
print(f.peek(64), raw.reads)
print(f.peek(1), raw.reads)
print(f.read1(10), raw.reads)
print(f.peek(0), raw.reads)
print(f.read(), f.peek(5))

# Two pickles down a pipe that stays open.
r, w = os.pipe()
pid = os.fork()
if pid == 0:
    import signal
    signal.alarm(10)
    with open(r, "rb") as src:
        ok = pickle.load(src) == {"a": 1} and pickle.load(src) == [1, (2, 3)]
    os._exit(0 if ok else 1)
os.write(w, pickle.dumps({"a": 1}) + pickle.dumps([1, (2, 3)]))
print("child", os.waitpid(pid, 0)[1])
os.close(r)
os.close(w)
