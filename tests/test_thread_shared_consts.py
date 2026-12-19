# Threads loading the same constants: their refcounts move to per-thread
# shards, and every value must survive that, outlive its code object where a
# reference escaped, and go when nothing refers to it.
import gc
import sys
import threading

SPACE = {}
exec('''
def work(n, out):
    last = None
    for i in range(n):
        a = "two words"
        b = b"raw bytes"
        c = (1, "x y", 2.5)
        d = 123456789012345678901234567890
        e = 1j
        last = (a, b, c, d, e)
        if len(a) + len(b) + len(c) != 21 or d % 7 != 0 or e * e != -1:
            out.append("bad")
    out.append(last)
''', SPACE)


def run(work, threads, n):
    out = []
    ts = [threading.Thread(target=work, args=(n, out)) for _ in range(threads)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    return out


out = run(SPACE["work"], 6, 20000)
print(len(out), len(set(out)), out[0])
print("one object each:", all(a is b for a, b in zip(out[0], out[1])))

# The code object goes; what escaped stays.
SPACE.clear()
kept = out[0]
out.clear()
gc.collect()
print(kept)

# Many short-lived code objects: shard slots are reclaimed, not used up.
for i in range(300):
    space = {}
    exec(f"def w(n, out):\n"
         f"    for _ in range(n):\n"
         f"        s = 'const number {i}'\n"
         f"        t = (s, {i}, 'tail {i}')\n"
         f"    out.append(t)", space)
    got = run(space["w"], 2, 200)
    if got != [(f"const number {i}", i, f"tail {i}")] * 2:
        print("wrong", i, got)
print("done")
