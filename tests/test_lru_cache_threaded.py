"""Stress test for free-threaded functools.lru_cache (hits, evictions, cache_clear races)."""

import functools
import threading


def run_stress():
    @functools.lru_cache(maxsize=16)
    def bounded(x):
        return (x, x * x)

    @functools.lru_cache(maxsize=None)
    def unbounded(x):
        return (x, x + 1)

    errors = []
    barrier = threading.Barrier(9)

    def worker(tid):
        try:
            barrier.wait()
            for i in range(400):
                k = (tid * 13 + i) % 40
                r = bounded(k)
                assert r == (k, k * k), (k, r)
                u = unbounded(k)
                assert u == (k, k + 1), (k, u)
                if i % 37 == 0:
                    bounded.cache_info()
                    unbounded.cache_info()
        except Exception as e:
            errors.append(e)

    def clearer():
        try:
            barrier.wait()
            for _ in range(120):
                bounded.cache_clear()
                unbounded.cache_clear()
        except Exception as e:
            errors.append(e)

    threads = [threading.Thread(target=worker, args=(t,)) for t in range(8)]
    threads.append(threading.Thread(target=clearer))
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=20.0)
        assert not t.is_alive(), "lru_cache stress thread hung"
    assert not errors, f"worker errors: {errors!r}"


for _ in range(3):
    run_stress()
print("LRU_THREADED_OK")
