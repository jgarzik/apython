"""Regression tests for free-threaded list(dict) atomicity, GC BRC fixpoint
drain, and object.__getattribute__ not invoking __getattr__.
"""
import gc
import sys
import threading
import time
import weakref


def test_list_dict_atomic_concurrent():
    d = {i: i for i in range(200)}
    stop = threading.Event()
    errors = []

    def mutator():
        k = 200
        while not stop.is_set():
            d[k] = k
            d.pop(k - 100, None)
            k += 1

    def reader():
        try:
            for _ in range(300):
                ks = list(d)
                assert isinstance(ks, list)
                ks2 = list(d.keys())
                assert isinstance(ks2, list)
                vs = list(d.values())
                assert isinstance(vs, list)
                acc = []
                acc.extend(d)
                assert isinstance(acc, list)
        except Exception as e:
            errors.append(e)

    tm = threading.Thread(target=mutator)
    tr = threading.Thread(target=reader)
    tm.start()
    tr.start()
    tr.join()
    stop.set()
    tm.join()
    assert not errors, f"concurrent list(dict) failed: {errors!r}"


def test_gc_brc_fixpoint_drain_threadpool():
    from multiprocessing.pool import ThreadPool

    class Tracked:
        pass

    def identity(x):
        return x

    with ThreadPool(4) as pool:
        for _ in range(20):
            pool.map(identity, [1, 2, 3])
        objs = [Tracked() for _ in range(10)]
        refs = [weakref.ref(o) for o in objs]
        pool.map(identity, objs)
        del objs
        time.sleep(0.05)
        gc.collect()
        alive = [r() for r in refs if r() is not None]
        assert not alive, f"expected 0 alive after 1 gc.collect(), got {len(alive)}"


def test_object_getattribute_skips_getattr():
    # 1. NamespaceProxy pattern: __getattr__ calling object.__getattribute__
    class Proxy:
        def __getattr__(self, key):
            if key.startswith("_"):
                return object.__getattribute__(self, key)
            return f"proxied:{key}"

    p = Proxy()
    assert p.hello == "proxied:hello"
    assert getattr(p, "_isauto", False) is False
    try:
        object.__getattribute__(p, "hello")
        raise AssertionError("expected AttributeError from object.__getattribute__")
    except AttributeError:
        pass

    # 2. Property raising AttributeError + property accessing self.other
    class WithProp:
        @property
        def bad(self):
            raise AttributeError("from prop")

        @property
        def delegating(self):
            return self.dynamic_other

        def __getattr__(self, name):
            return f"fallback:{name}"

    g = WithProp()
    assert g.bad == "fallback:bad"
    try:
        object.__getattribute__(g, "bad")
        raise AssertionError("expected AttributeError from object.__getattribute__ on bad prop")
    except AttributeError as e:
        assert "from prop" in str(e), f"unexpected msg: {e}"
    # Inside object.__getattribute__(g, 'delegating'), accessing self.dynamic_other
    # MUST still consult __getattr__ normally.
    assert object.__getattribute__(g, "delegating") == "fallback:dynamic_other"

    # 3. Exception subclass with __getattr__
    class ExcWithGetattr(Exception):
        def __getattr__(self, name):
            return f"exc:{name}"

    ex = ExcWithGetattr("boom")
    assert ex.foo == "exc:foo"
    try:
        object.__getattribute__(ex, "foo")
        raise AssertionError("expected AttributeError from object.__getattribute__ on Exc")
    except AttributeError:
        pass


if __name__ == "__main__":
    tests = [
        test_list_dict_atomic_concurrent,
        test_gc_brc_fixpoint_drain_threadpool,
        test_object_getattribute_skips_getattr,
    ]
    failed = 0
    for fn in tests:
        try:
            fn()
            print(f"PASS {fn.__name__}")
        except Exception as e:
            print(f"FAIL {fn.__name__}: {type(e).__name__}: {e}")
            failed += 1
    sys.exit(1 if failed else 0)
