"""Tests for _multiprocessing, SemLock, descriptor types, and ProcessPoolExecutor."""

import concurrent.futures as cf
import gc
import itertools
import math
import multiprocessing as mp
import os
import threading
import time
import types
import _multiprocessing as _mp
from multiprocessing.reduction import ForkingPickler


def _square(x):
    return x * x


def _put_square(x, q):
    q.put(x * x)


def test_semlock_and_primitives():
    assert _mp.flags == {"HAVE_SEM_OPEN": 1, "HAVE_SEM_TIMEDWAIT": 1}
    assert _mp.SemLock.SEM_VALUE_MAX == 2147483647

    lk = mp.Lock()
    assert lk.acquire(block=False) is True
    assert lk.acquire(block=False) is False
    assert lk.acquire(timeout=0.01) is False
    lk.release()
    with lk:
        assert lk._semlock._count() == 1
        assert lk._semlock._is_zero() is True

    rlk = mp.RLock()
    try:
        rlk.release()
        raise AssertionError("expected AssertionError")
    except AssertionError:
        pass
    with rlk:
        with rlk:
            assert rlk._semlock._count() == 2
            assert rlk._semlock._is_mine() is True
    assert rlk._semlock._count() == 0

    sem = mp.BoundedSemaphore(2)
    assert sem.get_value() == 2
    assert sem.acquire(block=False) is True
    assert sem.get_value() == 1
    sem.release()
    try:
        sem.release()
        raise AssertionError("expected ValueError")
    except ValueError:
        pass

    # Subclass with __dict__ and __slots__
    class Sub(_mp.SemLock):
        pass

    class SubSlots(_mp.SemLock):
        __slots__ = ("label",)

    nm1 = f"/apython_ut_sl1_{os.getpid()}"
    s1 = Sub(1, 1, 5, nm1, False)
    s1.tag = "dict-ok"
    assert s1.tag == "dict-ok" and s1.name == nm1
    assert s1.acquire(False) is True
    s1.release()
    _mp.sem_unlink(nm1)
    del s1

    nm2 = f"/apython_ut_sl2_{os.getpid()}"
    s2 = SubSlots(0, 1, 1, nm2, True)
    s2.label = "slots-ok"
    assert s2.label == "slots-ok" and s2.name is None
    with s2:
        assert s2._is_mine() is True
    del s2
    gc.collect()


def test_descriptors_and_module_pickling():
    assert type(len).__name__ == "builtin_function_or_method"
    assert type(list.append) is types.MethodDescriptorType
    assert type(int.__add__) is types.WrapperDescriptorType
    assert time.sleep.__module__ == "time"
    assert math.sin.__module__ == "math"
    assert os.getpid.__module__ == "posix"
    assert len.__module__ == "builtins"

    for fn in (len, abs, id, getattr, time.sleep, math.sin, os.getpid,
               list.append, str.upper, int.__add__):
        assert ForkingPickler.loads(ForkingPickler.dumps(fn)) is fn


def test_itertools_count_thread_safety():
    c = itertools.count()
    buckets = [[] for _ in range(4)]

    def run(idx):
        out = buckets[idx]
        for _ in range(500):
            out.append(next(c))

    threads = [threading.Thread(target=run, args=(i,)) for i in range(4)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    all_vals = [v for b in buckets for v in b]
    assert len(all_vals) == 2000 and len(set(all_vals)) == 2000


def test_fork_spawn_forkserver():
    for method in ("fork", "spawn", "forkserver"):
        ctx = mp.get_context(method)
        q = ctx.Queue()
        p = ctx.Process(target=q.put, args=(method,))
        p.start()
        assert q.get(timeout=10) == method
        p.join(timeout=10)
        assert p.exitcode == 0

        with cf.ProcessPoolExecutor(max_workers=2, mp_context=ctx) as ex:
            assert ex.submit(abs, -7).result(timeout=10) == 7

    # Shared ctypes Value/Array/Barrier over fork
    ctx = mp.get_context("fork")
    v = ctx.Value("i", 10)
    arr = ctx.Array("i", [1, 2, 3])
    b = ctx.Barrier(1)
    assert v.value == 10 and list(arr) == [1, 2, 3] and b.wait() == 0

    q = ctx.Queue()
    p = ctx.Process(target=_put_square, args=(9, q))
    p.start()
    assert q.get(timeout=10) == 81
    p.join(timeout=10)
    assert p.exitcode == 0

    with ctx.Pool(2) as pool:
        assert pool.map(_square, [1, 2, 3, 4]) == [1, 4, 9, 16]


if __name__ == "__main__":
    test_semlock_and_primitives()
    test_descriptors_and_module_pickling()
    test_itertools_count_thread_safety()
    test_fork_spawn_forkserver()
    print("multiprocessing ok")
