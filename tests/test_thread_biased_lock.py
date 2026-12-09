"""Stress tests for adaptive asymmetric biased OBJ_LOCK and bulk revocation."""

import os
import threading


class Box:
    def __init__(self):
        self.x = 0


class SlotBox:
    __slots__ = ("x",)

    def __init__(self):
        self.x = 0


# 1. Thread-local biased fast path (no cross-thread contention)
def test_thread_local():
    errors = []

    def worker(tid):
        try:
            b = Box()
            sb = SlotBox()
            d = {"k": 0}
            lst = [0]
            s = {0}
            for i in range(1, 5001):
                b.x = b.x + 1
                sb.x = sb.x + 1
                d["k"] = d["k"] + 1
                lst.append(i)
                lst.pop()
                s.add(i & 7)
            assert b.x == 5000
            assert sb.x == 5000
            assert d["k"] == 5000
            assert lst == [0]
            assert len(s) == 8
        except BaseException as e:
            errors.append(e)

    ts = [threading.Thread(target=worker, args=(i,)) for i in range(6)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    assert not errors, errors


# 2. Biased -> inflated revocation under simultaneous owner + peer mutation
def test_revocation_races():
    errors = []
    for round_i in range(40):
        # Owner thread creates objects and immediately mutates them in a tight
        # loop while peers race to lock & mutate the exact same objects.
        ready = threading.Event()
        shared = {}

        def owner():
            try:
                d = {f"o{i}": i for i in range(8)}
                lst = [0]
                b = Box()
                sb = SlotBox()
                shared["d"] = d
                shared["lst"] = lst
                shared["b"] = b
                shared["sb"] = sb
                ready.set()
                for i in range(2000):
                    d[f"own_{i & 15}"] = i
                    lst.append(1)
                    b.x = i
                    sb.x = i
            except BaseException as e:
                errors.append(e)

        def peer(pid):
            try:
                ready.wait()
                d = shared["d"]
                lst = shared["lst"]
                b = shared["b"]
                sb = shared["sb"]
                for i in range(2000):
                    d[f"p{pid}_{i & 15}"] = i
                    lst.append(2)
                    _ = b.x
                    b.x = i
                    _ = sb.x
                    sb.x = i
            except BaseException as e:
                errors.append(e)

        to = threading.Thread(target=owner)
        peers = [threading.Thread(target=peer, args=(p,)) for p in range(3)]
        to.start()
        for p in peers:
            p.start()
        to.join()
        for p in peers:
            p.join()
        assert not errors, errors
        # 1 (init) + 2000 (owner) + 3 * 2000 (peers) == 8001
        assert len(shared["lst"]) == 8001, (round_i, len(shared["lst"]))
        assert shared["lst"].count(1) == 2000
        assert shared["lst"].count(2) == 6000


# 3. Bulk owner revocation on batch handoff (defeats JEP 374 IPI storms)
def test_bulk_revocation_handoff():
    errors = []
    n_items = 2000
    batch = [None]
    ready = threading.Event()
    done = threading.Event()

    def producer():
        try:
            # Allocate all objects before any consumer touches them (all biased)
            batch[0] = [{"v": i} for i in range(n_items)]
            ready.set()
            # Keep allocating while consumers trigger bulk revocation (>= 64)
            extra = [{"v": i} for i in range(500)]
            assert len(extra) == 500
            done.wait()
        except BaseException as e:
            errors.append(e)

    def consumer(cid):
        try:
            ready.wait()
            arr = batch[0]
            for i in range(cid, n_items, 4):
                d = arr[i]
                d["v"] += 1
                d["c"] = cid
        except BaseException as e:
            errors.append(e)

    tp = threading.Thread(target=producer)
    cs = [threading.Thread(target=consumer, args=(c,)) for c in range(4)]
    tp.start()
    for c in cs:
        c.start()
    for c in cs:
        c.join()
    done.set()
    tp.join()
    assert not errors, errors
    arr = batch[0]
    for i in range(n_items):
        assert arr[i]["v"] == i + 1
        assert arr[i]["c"] == i % 4


# 4. OBJ_LOCK2 opposing lock orders and aliasing across biased/inflated containers
def test_lock2_deadlock_freedom():
    errors = []
    d1 = {"a": 1, "b": 2}
    d2 = {"c": 3, "d": 4}
    s1 = {1, 2, 3}
    s2 = {3, 4, 5}
    l1 = [1, 2]
    l2 = [3, 4]

    def worker(order):
        try:
            for _ in range(1500):
                if order == 0:
                    try:
                        d1.update(d2)
                    except RuntimeError:
                        pass
                    d1.update(d1)
                    s1.intersection(s2)
                    _ = l1 == l2
                    _ = d1 == d2
                else:
                    try:
                        d2.update(d1)
                    except RuntimeError:
                        pass
                    d2.update(d2)
                    s2.intersection(s1)
                    _ = l2 == l1
                    _ = d2 == d1
        except BaseException as e:
            errors.append(e)

    ts = [threading.Thread(target=worker, args=(i & 1,)) for i in range(4)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    assert not errors, errors


# 5. Unlatch -> relatch cycle resets revocation state cleanly
def test_unlatch_relatch():
    # Previous tests ran threads and joined them; run a pure ST loop so
    # rt_try_unlatch_threading fires, then run another MT wave.
    b = Box()
    for _ in range(5000):
        b.x = b.x + 1
    assert b.x == 5000
    test_bulk_revocation_handoff()


# 6. Fork safety after biased locking & bulk revocation
def test_fork_after_biased():
    if not hasattr(os, "fork"):
        return
    pid = os.fork()
    if pid == 0:
        try:
            b = Box()
            for _ in range(1000):
                b.x = b.x + 1
            assert b.x == 1000
            test_thread_local()
            test_bulk_revocation_handoff()
            os._exit(0)
        except BaseException:
            os._exit(1)
    _, status = os.waitpid(pid, 0)
    assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0, status


test_thread_local()
test_revocation_races()
test_bulk_revocation_handoff()
test_lock2_deadlock_freedom()
test_unlatch_relatch()
test_fork_after_biased()
print("ok")
