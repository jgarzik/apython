"""Stress & correctness tests for Slotted Sharded RC (REF_TID_SHARDED)."""
import gc
import os
import sys
import threading
import warnings
import weakref


def mod_func(x):
    return x + 1


class ModClass:
    def method(self, x):
        return x * 2


def test_shared_callee_correctness_and_refcount():
    errors = []
    ready = threading.Barrier(4)
    done = threading.Event()
    rc_samples = []

    def worker(tid):
        try:
            c = ModClass()
            ready.wait()
            acc = 0
            for i in range(50_000):
                acc += mod_func(i) + c.method(i)
            assert acc == sum(i + 1 + i * 2 for i in range(50_000))
            ready.wait()
            if tid == 0:
                rc_samples.append(sys.getrefcount(mod_func))
                rc_samples.append(sys.getrefcount(ModClass))
            ready.wait()
            done.wait(timeout=5.0)
        except BaseException as e:
            errors.append(e)

    ts = [threading.Thread(target=worker, args=(k,)) for k in range(4)]
    for t in ts:
        t.start()
    done.set()
    for t in ts:
        t.join()
    assert not errors, f"unexpected errors: {errors}"
    assert len(rc_samples) == 2 and all(rc >= 2 for rc in rc_samples), f"bad rc_samples: {rc_samples}"


def test_promoted_dynamic_func_and_class_reclaimed():
    # Dynamically create functions & classes (including cyclic ones), share them
    # across threads so they promote to REF_TID_SHARDED, then drop them and
    # verify GC reclaims every single one (zero leaks).
    objs = []
    refs = []
    for k in range(40):
        def fn(x, k=k):
            return x + k
        class Dyn:
            def m(self, x, k=k):
                return x + k
        # Make half of them cyclic (fn references itself; Dyn references itself)
        if k & 1:
            fn.self_ref = fn
            Dyn.self_ref = Dyn
        objs.append((fn, Dyn))
        refs.append(weakref.ref(fn))
        refs.append(weakref.ref(Dyn))

    def exercise():
        for fn, Dyn in objs:
            d = Dyn()
            for i in range(50):
                assert fn(i) == d.m(i)

    ts = [threading.Thread(target=exercise) for _ in range(4)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()

    del fn, Dyn
    objs.clear()
    gc.collect()
    alive = sum(1 for r in refs if r() is not None)
    assert alive == 0, f"expected 0 leaked promoted objects, got {alive}"


def test_promoted_reclaimed_while_threaded():
    # Verify GC reclaims sharded objects EVEN WHILE another thread is alive
    # (so sharded_rc_sync_stw + sharded_rc_demote_obj_stw are exercised directly).
    stop = threading.Event()
    bg = threading.Thread(target=stop.wait)
    bg.start()
    try:
        refs = []
        holder = []
        for k in range(20):
            def fn(x, k=k):
                return x + k
            if k & 1:
                fn.cyc = fn
            holder.append(fn)
            refs.append(weakref.ref(fn))

        def touch():
            for fn in holder:
                for i in range(200):
                    fn(i)

        w = threading.Thread(target=touch)
        w.start()
        w.join()

        del fn
        holder.clear()
        gc.collect()
        alive = sum(1 for r in refs if r() is not None)
        assert alive == 0, f"expected 0 leaked promoted objects while threaded, got {alive}"
    finally:
        stop.set()
        bg.join()


def test_fork_with_sharded_objects():
    if not hasattr(os, "fork"):
        return
    stop = threading.Event()
    ready = threading.Event()

    def touch_and_wait():
        for i in range(500):
            mod_func(i)
        ready.set()
        stop.wait()

    bg = threading.Thread(target=touch_and_wait)
    bg.start()
    ready.wait()
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", DeprecationWarning)
            pid = os.fork()
        if pid == 0:
            # Child must survive with sharded objects demoted cleanly
            assert mod_func(41) == 42
            assert ModClass().method(21) == 42
            os._exit(0)
        _, status = os.waitpid(pid, 0)
        assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0
    finally:
        stop.set()
        bg.join()


if __name__ == "__main__":
    test_shared_callee_correctness_and_refcount()
    test_promoted_dynamic_func_and_class_reclaimed()
    test_promoted_reclaimed_while_threaded()
    test_fork_with_sharded_objects()
    print("OK")
