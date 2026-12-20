"""Test rt_threaded un-latching across repeated thread lifetimes and BRC handoff."""
import gc
import threading
import time
import weakref


class Box:
    def __init__(self, x):
        self.x = x


def test_repeated_unlatch_and_relatch():
    shared = []
    for round_i in range(25):
        produced = []

        def worker(r):
            # Create worker-owned objects that outlive the worker thread
            d = {"k": r, "lst": [r, r + 1]}
            b = Box(r)
            produced.append((d, b))
            for j in range(100):
                b.x = b.x + 1
                d[j & 7] = j

        ts = [threading.Thread(target=worker, args=(round_i * 4 + k,)) for k in range(3)]
        for t in ts:
            t.start()
        for t in ts:
            t.join()

        # Main thread mutates objects created by now-exited worker threads
        # across the rt_threaded 1 -> 0 unlatch transition.
        for d, b in produced:
            b.x += 1
            d["main"] = round_i
            shared.append((d, b))

    # Drop all worker-owned objects in single-threaded mode and verify cleanup.
    refs = [weakref.ref(b) for _, b in shared]
    del produced, d, b
    shared.clear()
    gc.collect()
    assert all(r() is None for r in refs), "worker-owned objects leaked after unlatch"


def test_unlatch_recovers_single_thread_speed():
    def attr_loop(n):
        b = Box(0)
        for _ in range(n):
            b.x = b.x + 1
        return b.x

    def best():
        # The best of several: another program may take the CPU during one.
        times = []
        for _ in range(8):
            t0 = time.perf_counter()
            assert attr_loop(100_000) == 100_000
            times.append(time.perf_counter() - t0)
        return min(times)

    # Untaxed baseline before any thread starts in this helper
    attr_loop(50_000)
    t_before = best()

    # Start and join a trivial thread
    t = threading.Thread(target=lambda: None)
    t.start()
    t.join()

    # Let the exiting thread unlink and trigger eval_breaker unlatch
    attr_loop(50_000)
    t_after = best()

    ratio = t_after / t_before
    assert ratio < 2.0, f"expected unlatched speed recovery, got {ratio:.2f}x ({t_before*1000:.1f}ms -> {t_after*1000:.1f}ms)"


def test_contention_under_inline_obj_lock():
    # Heavily contend a single shared dict and list across 4 threads to exercise
    # the inline OBJ_LOCK / OBJ_UNLOCK fast and slow (futex wait/wake) paths.
    d = {}
    lst = []
    errors = []

    def hammer(tid):
        try:
            for i in range(5000):
                d[i & 31] = (tid, i)
                lst.append(i)
                if len(lst) > 16:
                    try:
                        lst.pop()
                    except IndexError:
                        pass
        except BaseException as e:
            errors.append(e)

    ts = [threading.Thread(target=hammer, args=(k,)) for k in range(4)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    assert not errors, f"unexpected errors: {errors}"
    assert len(d) == 32


if __name__ == "__main__":
    test_unlatch_recovers_single_thread_speed()
    test_repeated_unlatch_and_relatch()
    test_contention_under_inline_obj_lock()
    print("OK")
