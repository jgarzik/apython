"""Memory that runs out through many small objects is a MemoryError too, the
program goes on after it, and the limit it hits is the one it was given."""
import resource
import subprocess
import sys
import threading

MIB = 1 << 20


def limit(mib):
    resource.setrlimit(resource.RLIMIT_AS, (mib * MIB, mib * MIB))


class Node:
    def __init__(self, next):
        self.next = next
        self.me = [self]


def lists():
    x = []
    while True:
        x.append([])


def chain():
    x = None
    while True:
        x = (x, 1.5)


def nodes():
    x = None
    while True:
        x = Node(x)


def strings():
    return [str(i) * 5 for i in range(1 << 40)]


def table():
    d = {}
    i = 0
    while True:
        d[i] = str(i)
        i += 1


def generated():
    def g():
        while True:
            yield bytearray(100)
    return list(g())


def blocks():
    return [bytes(100000) for i in range(1 << 40)]


def churn():
    return sum(len([i, i + 1]) for i in range(300000))


def try_all(rounds):
    for r in range(rounds):
        for f in lists, chain, strings, table, generated, blocks:
            told = False
            try:
                f()
            except MemoryError:
                told = True         # everything f made is still there
            print(f.__name__, told, churn())


def mode_small():
    limit(250)
    try_all(2)


def mode_cycles():
    import gc
    limit(200)
    for r in range(3):
        try:
            nodes()
        except MemoryError:
            pass
        gc.collect()
        print("nodes", churn())


def mode_thread():
    limit(350)
    t = threading.Thread(target=try_all, args=(1,))
    t.start()
    t.join()
    print("thread done")


def mode_large():
    # nearly all of it in one piece, after it was started without a limit
    limit(1200)
    class Index:
        def __index__(self):
            return 900 * MIB

    for n in 900 * MIB, Index():
        print(len(bytes(n)), len(bytearray(n)))
    print(churn())


def mode_shift():
    limit(1000)
    for n in 1 << 34, 1 << 36, 1 << 45, (1 << 63) - 1, 1 << 63, 1 << 70:
        for a in 1, -3, 1 << 100:
            try:
                print(a << n)
            except (MemoryError, OverflowError) as e:
                print(n.bit_length(), type(e).__name__, str(e))
        print(0 << n)


if len(sys.argv) > 1:
    globals()["mode_" + sys.argv[1]]()
else:
    for mode in "small", "cycles", "thread", "large", "shift":
        r = subprocess.run([sys.executable, __file__, mode], capture_output=True, text=True)
        print(mode, r.returncode)
        print(r.stdout, end="")
        if r.returncode:
            print(r.stderr[-300:])
    # started under the limit, rather than given one later
    for mib in 60, 150, 600:
        r = subprocess.run([sys.executable, "-c", "print(len([[i] for i in range(100000)]))"],
                           capture_output=True, text=True, preexec_fn=lambda: limit(mib))
        print(mib, r.returncode, r.stdout, r.stderr[-300:], end="")
