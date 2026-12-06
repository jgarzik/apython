"""Stress test: concurrent module-global writes vs readers and builtin IC."""
import gc
import threading
import time

# 1. Global value writes (immediates and heap objects) while readers hit
#    both LOAD_GLOBAL_MODULE and LOAD_GLOBAL_BUILTIN.
G_INT = 0
G_OBJ = [0]
deleted_count = 0
deleted_lock = threading.Lock()


class Tracked:
    def __init__(self, v):
        self.v = v

    def __del__(self):
        global deleted_count
        with deleted_lock:
            deleted_count += 1


def test_concurrent_global_writes_and_builtin_reads():
    global G_INT, G_OBJ
    stop = threading.Event()
    errors = []

    def reader_builtin():
        a = [1, 2, 3]
        acc = 0
        try:
            for _ in range(50_000):
                acc += len(a)
                if stop.is_set():
                    break
            assert acc > 0
        except BaseException as e:
            errors.append(e)

    def reader_global():
        try:
            for _ in range(50_000):
                v = G_INT
                assert isinstance(v, int)
                o = G_OBJ
                assert isinstance(o, (list, Tracked))
                if stop.is_set():
                    break
        except BaseException as e:
            errors.append(e)

    def writer():
        global G_INT, G_OBJ
        try:
            for i in range(2000):
                G_INT = i
                if (i & 3) == 0:
                    G_OBJ = Tracked(i)
                else:
                    G_OBJ = [i]
        except BaseException as e:
            errors.append(e)
        finally:
            stop.set()

    threads = [
        threading.Thread(target=reader_builtin),
        threading.Thread(target=reader_builtin),
        threading.Thread(target=reader_global),
        threading.Thread(target=writer),
    ]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    assert not errors, f"unexpected errors: {errors}"
    G_OBJ = [0]
    gc.collect()
    # Every Tracked(i) for i in range(0, 2000, 4) -> 500 instances must be reclaimed.
    assert deleted_count == 500, f"expected 500 reclaimed Tracked objects, got {deleted_count}"


# 2. Structural global changes (shadowing a builtin and deleting the shadow)
#    must invalidate LOAD_GLOBAL_BUILTIN immediately and restore it after del.
def _call_abs(x):
    return abs(x)


def test_builtin_shadow_and_unshadow():
    # Warm up LOAD_GLOBAL_BUILTIN cache
    for _ in range(10):
        assert _call_abs(-5) == 5

    # Value-only global write must NOT break _call_abs
    global G_INT
    G_INT = 999
    assert _call_abs(-7) == 7

    # Structural insert shadowing `abs` MUST invalidate dk_keys_version
    globals()["abs"] = lambda x: x * 10
    try:
        assert _call_abs(-5) == -50
    finally:
        del globals()["abs"]

    # After deleting shadow, builtin `abs` is visible again
    assert _call_abs(-9) == 9


def test_concurrent_shadow_and_del():
    errors = []
    stop = threading.Event()

    def reader():
        try:
            for _ in range(20_000):
                r = _call_abs(-3)
                assert r in (3, -30), f"unexpected abs(-3) -> {r}"
                if stop.is_set():
                    break
        except BaseException as e:
            errors.append(e)

    def toggler():
        try:
            for _ in range(200):
                globals()["abs"] = lambda x: x * 10
                del globals()["abs"]
        except BaseException as e:
            errors.append(e)
        finally:
            stop.set()

    ts = [
        threading.Thread(target=reader),
        threading.Thread(target=reader),
        threading.Thread(target=toggler),
    ]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    assert not errors, f"unexpected errors: {errors}"
    assert _call_abs(-4) == 4


if __name__ == "__main__":
    test_concurrent_global_writes_and_builtin_reads()
    test_builtin_shadow_and_unshadow()
    test_concurrent_shadow_and_del()
    print("OK")
