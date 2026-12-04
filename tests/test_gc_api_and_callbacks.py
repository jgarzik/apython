# Tests for gc.is_finalized, gc.callbacks, gc.get_objects generation bounds,
# gc.get_referents on containers with immediate values, and gc.is_tracked on
# bare object() instances.

import gc


def test_is_finalized():
    storage = []

    class Lazarus:
        def __del__(self):
            storage.append(self)

    laz = Lazarus()
    before = (gc.is_finalized(3), gc.is_finalized("abc"), gc.is_finalized(laz))
    del laz
    gc.collect()
    laz = storage.pop()
    after = gc.is_finalized(laz)
    print("is_finalized", before, after)


def test_get_objects_bounds():
    errs = []
    for g in (-1000, -1, 3):
        try:
            gc.get_objects(g)
            errs.append((g, "no_error"))
        except ValueError as e:
            errs.append((g, type(e).__name__, str(e)))
    ok_none = isinstance(gc.get_objects(None), list)
    ok_0 = isinstance(gc.get_objects(0), list)
    print("get_objects_bounds", errs, ok_none, ok_0)


def test_callbacks():
    events = []

    def cb1(phase, info):
        events.append((1, phase, info["generation"],
                       "collected" in info, "uncollectable" in info))

    def cb2(phase, info):
        events.append((2, phase, info["generation"],
                       "collected" in info, "uncollectable" in info))

    gc.collect()
    gc.callbacks.append(cb1)
    gc.callbacks.append(cb2)
    try:
        gc.collect(1)
        gc.collect(2)
    finally:
        gc.callbacks.remove(cb1)
        gc.callbacks.remove(cb2)
    print("callbacks", events)

    # Allocating > gen0 threshold inside a "stop" callback must not re-enter
    # collection recursively (as in test_generators.test_handle_frame_object_in_creation).
    calls = []

    def alloc_cb(phase, info):
        calls.append(phase)
        _ = [[i] for i in range(1200)]

    gc.collect()
    gc.callbacks.append(alloc_cb)
    try:
        gc.collect(0)
    finally:
        gc.callbacks.remove(alloc_cb)
    print("callback_reentry", calls)


def test_get_referents_immediates():
    print("ref_list", sorted(gc.get_referents([1, 3, 5])))
    print("ref_tuple", sorted(gc.get_referents((1, 3, 5))))
    print("ref_dict", sorted(gc.get_referents({1: 3, 5: 7})))
    print("ref_str_dict", sorted(gc.get_referents({"a": 1, "b": 2})))
    print("ref_mixed_dict", sorted(gc.get_referents({"a": 1, 2: 3}), key=repr))
    print("ref_set", sorted(gc.get_referents({2, 4, 6})))
    print("ref_frozenset", sorted(gc.get_referents(frozenset({8, 9}))))
    print("ref_multi", sorted(gc.get_referents([1, 2], {3: 4}, (0, 0, 0))))
    print("ref_atomic", gc.get_referents(1, "a", 4j))


def test_concurrent_walks():
    import threading

    lst = [1, 2, 3]
    dct = {1: 2}
    st = {1, 2}
    stop = threading.Event()
    errors = []

    def noop(phase, info):
        pass

    def mutator():
        try:
            i = 0
            while not stop.is_set():
                lst.append(i)
                if len(lst) > 32:
                    lst.clear()
                dct[i & 31] = i
                if len(dct) > 16:
                    dct.clear()
                st.add(i & 31)
                if len(st) > 16:
                    st.clear()
                gc.callbacks.append(noop)
                try:
                    gc.callbacks.remove(noop)
                except ValueError:
                    pass
                i += 1
        except BaseException as exc:
            errors.append(exc)

    t = threading.Thread(target=mutator)
    t.start()
    try:
        for _ in range(150):
            gc.get_referents(lst, dct, st)
            gc.collect(0)
    finally:
        stop.set()
        t.join()
        while noop in gc.callbacks:
            gc.callbacks.remove(noop)
    print("concurrent_walks", not errors)


def test_is_tracked_object():
    class UserClass:
        pass

    class UserClassSlots:
        __slots__ = ()

    print("is_tracked",
          gc.is_tracked(object()),
          gc.is_tracked(object),
          gc.is_tracked(UserClass()),
          gc.is_tracked(UserClassSlots()))


test_is_finalized()
test_get_objects_bounds()
test_callbacks()
test_get_referents_immediates()
test_concurrent_walks()
test_is_tracked_object()
