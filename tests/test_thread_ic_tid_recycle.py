import threading


def f(x):
    return len(x)


def fake(_x):
    return -1


res = []


def body(role, lock):
    g = globals()
    if role == 0:
        g["marker"] = 1  # thread A stamps globals
    else:
        g["len"] = fake  # thread B shadows the builtin
    r = 0
    for _ in range(200):
        r = f([1, 2, 3])
    res.append((role, r))
    lock.release()


def noop():
    pass


# Start thread A, wait for it to finish
lk = threading.Lock()
lk.acquire()
t0 = threading.Thread(target=body, args=(0, lk))
t0.start()
lk.acquire()
t0.join()

# Spawn 32767 short-lived threads in batches so thread B's monotonic tid
# would alias thread A's 15-bit IC tag (tid_A + 32768) without tid recycling
# and unified dict versions.
BATCH = 64
remaining = 32767
while remaining > 0:
    n = BATCH if remaining >= BATCH else remaining
    ts = [threading.Thread(target=noop) for _ in range(n)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    remaining -= n

# Start thread B, which shadows `len` in globals()
t1 = threading.Thread(target=body, args=(1, lk))
t1.start()
lk.acquire()
t1.join()

# Clean up globals shadow before asserting
del globals()["len"]
del globals()["marker"]

assert res == [(0, 3), (1, -1)], f"IC alias wrong result: {res!r}"
print("ic tid recycle ok")
