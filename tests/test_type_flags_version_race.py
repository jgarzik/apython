import gc
import threading
import weakref


# Concurrency regression test for design review finding 9:
# Concurrent weakref registration (lock or TYPE_FLAG_WEAKREF), dynamic dunder
# slot installation (slot_ensure_table -> lock or TYPE_FLAG_OWNS_*), and
# attribute IC / tp_version updates must never lose TYPE_FLAG_WEAKREF or
# corrupt type versions.
def run_round():
    class C:
        def __init__(self, x):
            self.x = x

    barrier = threading.Barrier(4)
    refs = []
    errors = []

    def make_weakrefs():
        try:
            barrier.wait()
            for i in range(80):
                obj = C(i)
                r = weakref.ref(obj)
                assert r() is obj
                del obj
                assert r() is None, "weakref outlived referent (TYPE_FLAG_WEAKREF lost!)"
                refs.append(r)
        except Exception as e:
            errors.append(e)

    def install_slots():
        try:
            barrier.wait()
            for i in range(40):
                C.__add__ = lambda self, other: self.x + other
                C.__len__ = lambda self: 1
                C.__getitem__ = lambda self, k: k
                del C.__add__
                del C.__len__
                del C.__getitem__
        except Exception as e:
            errors.append(e)

    def read_attrs():
        try:
            barrier.wait()
            o = C(7)
            for _ in range(400):
                assert o.x == 7
        except Exception as e:
            errors.append(e)

    ts = [
        threading.Thread(target=make_weakrefs),
        threading.Thread(target=make_weakrefs),
        threading.Thread(target=install_slots),
        threading.Thread(target=read_attrs),
    ]
    for t in ts:
        t.start()
    for t in ts:
        t.join()

    assert not errors, f"errors: {errors!r}"
    gc.collect()
    assert all(r() is None for r in refs)


for _ in range(5):
    run_round()

print("type flags version race ok")
