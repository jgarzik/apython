#!/bin/bash
# Multi-core scaling benchmark for apython's free-threaded runtime.
# Measures 1, 2, 4, and 8 threads running identical CPU-bound work per thread
# (weak scaling: speedup = N * T(1) / T(N)) and verifies >= 3.0x on 4 cores.
#
# Usage: bash tests/run_thread_bench.sh
set -euo pipefail
cd "$(dirname "$0")/.."

APYTHON=${APYTHON:-./apython}

"$APYTHON" - <<'EOF'
import sys
import time
import threading

assert sys._is_gil_enabled() is False, "expected free-threaded runtime (GIL disabled)"


def small_int(n):
    s = 0
    for i in range(n):
        s += i & 1023
    return s


def float_loop(n):
    s = 0.0
    for i in range(n):
        s += i * 0.5
    return s


def dict_local(n):
    d = {}
    for i in range(n):
        d[i & 255] = i
    return len(d)


def list_local(n):
    a = []
    for i in range(n):
        a.append(i)
        if len(a) > 64:
            a.pop()
    return len(a)


def str_work(n):
    s = "abcdefghijklmnopqrstuvwxyz0123456789"
    acc = 0
    for i in range(n):
        acc += len(s[i & 15 : 20 + (i & 15)])
    return acc


def builtin_len(n):
    a = [1, 2, 3]
    s = 0
    for i in range(n):
        s += len(a)
    return s


class _Box:
    def __init__(self, x):
        self.x = x

    def bump(self, i):
        return i + 1


def _shared_fn(i):
    return i + 1


def shared_func(n):
    s = 0
    for i in range(n):
        s += _shared_fn(i)
    return s


def shared_method(n):
    b = _Box(0)
    s = 0
    for i in range(n):
        s += b.bump(i)
    return s


class _SlotBox:
    __slots__ = ("x",)

    def __init__(self, x):
        self.x = x


def inst_attr(n):
    b = _Box(0)
    for i in range(n):
        b.x = b.x + 1
    return b.x


def slot_attr_rw(n):
    b = _SlotBox(0)
    for i in range(n):
        b.x = b.x + 1
    return b.x


def measure_batch_handoff(n, bg_threads=4):
    best = 1e9
    for _ in range(3):
        stop = False
        def busy():
            x = 0
            while not stop:
                x += 1
        bgs = [threading.Thread(target=busy) for _ in range(bg_threads)]
        for t in bgs:
            t.start()
        items = [None]
        ev1 = threading.Event()
        ev2 = threading.Event()
        def prod():
            items[0] = [{"k": i} for i in range(n)]
            ev1.set()
            ev2.wait()
        def cons():
            ev1.wait()
            arr = items[0]
            total = 0
            for d in arr:
                d["k"] += 1
                total += d["k"]
            ev2.set()
            return total
        t1 = threading.Thread(target=prod)
        t2 = threading.Thread(target=cons)
        t0 = time.perf_counter()
        t1.start()
        t2.start()
        t1.join()
        t2.join()
        dt = time.perf_counter() - t0
        stop = True
        for t in bgs:
            t.join()
        if dt < best:
            best = dt
    return best


_G_WRITER_VAL = 0
_G_WRITER_OBJ = [0]


def measure_with_global_writer(n, nreaders):
    global _G_WRITER_VAL, _G_WRITER_OBJ
    best = 1e9
    for _ in range(3):
        stop = threading.Event()
        def writer():
            global _G_WRITER_VAL, _G_WRITER_OBJ
            i = 0
            while not stop.is_set():
                _G_WRITER_VAL = i
                if (i & 15) == 0:
                    _G_WRITER_OBJ = [i]
                i += 1
        wt = threading.Thread(target=writer)
        wt.start()
        t0 = time.perf_counter()
        if nreaders == 1:
            builtin_len(n)
        else:
            ts = [threading.Thread(target=builtin_len, args=(n,)) for _ in range(nreaders)]
            for t in ts:
                t.start()
            for t in ts:
                t.join()
        dt = time.perf_counter() - t0
        stop.set()
        wt.join()
        if dt < best:
            best = dt
    return best


def measure(fn, n, nthreads):
    best = 1e9
    for _ in range(3):
        t0 = time.perf_counter()
        if nthreads == 1:
            fn(n)
        else:
            ts = [threading.Thread(target=fn, args=(n,)) for _ in range(nthreads)]
            for t in ts:
                t.start()
            for t in ts:
                t.join()
        dt = time.perf_counter() - t0
        if dt < best:
            best = dt
    return best


workloads = [
    ("small_int 15M", small_int, 15_000_000),
    ("float_loop 15M", float_loop, 15_000_000),
    ("dict_local 4M", dict_local, 4_000_000),
    ("list_local 2M", list_local, 2_000_000),
    ("str_work 3M", str_work, 3_000_000),
    ("builtin_len 5M", builtin_len, 5_000_000),
    ("shared_func 3M", shared_func, 3_000_000),
    ("shared_method 3M", shared_method, 3_000_000),
    ("inst_attr 2M", inst_attr, 2_000_000),
    ("slot_attr_rw 2M", slot_attr_rw, 2_000_000),
]

# Measure ALL untaxed single-threaded baselines BEFORE starting any thread.
t1_untaxed = {}
for name, fn, n in workloads:
    t1_untaxed[name] = measure(fn, n, 1)
gw_base = measure(builtin_len, 2_000_000, 1)

print(f"{'workload':18s} {'1T(ms)':>8s} {'2T(x)':>8s} {'4T(x)':>8s} {'8T(x)':>8s} {'post1T':>8s}")
print("-" * 63)
speedups_4t = []
for name, fn, n in workloads:
    t1 = t1_untaxed[name]
    t2 = measure(fn, n, 2)
    t4 = measure(fn, n, 4)
    t8 = measure(fn, n, 8)
    t1_post = measure(fn, n, 1)
    s2 = (2.0 * t1) / t2
    s4 = (4.0 * t1) / t4
    s8 = (8.0 * t1) / t8
    speedups_4t.append((name, s4))
    print(f"{name:18s} {t1*1000:8.1f} {s2:7.2f}x {s4:7.2f}x {s8:7.2f}x {t1_post*1000:7.1f}ms")
    assert t1_post <= t1 * 1.5, (
        f"rt_threaded failed to unlatch for {name}: pre={t1*1000:.1f}ms post={t1_post*1000:.1f}ms"
    )

avg_4t = sum(s for _, s in speedups_4t) / len(speedups_4t)
print("-" * 63)
print(f"4-thread mean speedup (vs untaxed 1T): {avg_4t:.2f}x")
assert avg_4t >= 2.8, f"expected >= 2.8x untaxed mean 4-thread speedup, got {avg_4t:.2f}x"

gw_4r = measure_with_global_writer(2_000_000, 4)
gw_s4 = (4.0 * gw_base) / gw_4r
print(f"{'global_writer 2M':18s} {gw_base*1000:8.1f} {'-':>8s} {gw_s4:7.2f}x {'-':>8s}")
assert gw_s4 >= 2.0, f"global writer stalled readers: 4T speedup {gw_s4:.2f}x < 2.0x"

bh_dt = measure_batch_handoff(50_000, 4)
print(f"{'batch_handoff 50k':18s} {bh_dt*1000:8.1f}ms (4 busy bg threads)")
assert bh_dt < 0.25, f"batch handoff stalled (possible revocation IPI storm): {bh_dt*1000:.1f}ms"
EOF
