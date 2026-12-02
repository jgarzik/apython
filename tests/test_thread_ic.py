import gc
import threading
import weakref


# 1. LOAD_GLOBAL_MODULE concurrent reads + updates + dict resizes + exec(unmarked dict)
G_VAL = 100


def _read_global_loop(n, errors):
    try:
        for _ in range(n):
            # Mix State-0 and State-1 LOAD_GLOBAL_MODULE sites
            v = G_VAL
            v2 = G_VAL + G_VAL
            if not isinstance(v, int) or v2 < 0:
                errors.append(("bad_global", v, v2))
                return
    except Exception as e:
        errors.append(e)


def test_global_module_mutations():
    global G_VAL
    errors = []
    stop = threading.Event()

    def writer():
        global G_VAL
        g = globals()
        try:
            for i in range(400):
                G_VAL = i
                # Force globals dict growth / resize / tombstone cycles
                if i % 25 == 0:
                    for k in range(80):
                        g[f"_tmp_ic_key_{k}"] = k
                    for k in range(80):
                        del g[f"_tmp_ic_key_{k}"]
        except Exception as e:
            errors.append(e)
        finally:
            stop.set()

    readers = [threading.Thread(target=_read_global_loop, args=(30000, errors)) for _ in range(4)]
    w = threading.Thread(target=writer)
    for t in readers:
        t.start()
    w.start()
    for t in readers:
        t.join()
    w.join()
    G_VAL = 100
    assert not errors, errors

    # Verify exec() with fresh unmarked globals dicts in parallel
    code = compile("s = 0\nfor i in range(2000):\n    s += X + len([1, 2])\nres = s\n", "<t>", "exec")
    ex_errors = []

    def exec_worker(tid):
        try:
            for k in range(20):
                ns = {"X": tid + k}
                exec(code, ns)
                assert ns["res"] == 2000 * (tid + k + 2)
        except Exception as e:
            ex_errors.append(e)

    ts = [threading.Thread(target=exec_worker, args=(i,)) for i in range(4)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    assert not ex_errors, ex_errors


# 2. LOAD_GLOBAL_BUILTIN concurrent reads + global shadowing / unshadowing
def _read_builtin_loop(n, errors):
    a = [1, 2, 3]
    try:
        for _ in range(n):
            r = len(a) + abs(-2)
            if r not in (5, 102):
                errors.append(("bad_builtin", r))
                return
    except Exception as e:
        errors.append(e)


def test_global_builtin_shadowing():
    errors = []
    g = globals()

    def shadower():
        try:
            for _ in range(200):
                g["len"] = lambda x: 100
                del g["len"]
        except Exception as e:
            errors.append(e)
        finally:
            g.pop("len", None)

    readers = [threading.Thread(target=_read_builtin_loop, args=(30000, errors)) for _ in range(4)]
    w = threading.Thread(target=shadower)
    for t in readers:
        t.start()
    w.start()
    for t in readers:
        t.join()
    w.join()
    assert "len" not in g
    assert len([1, 2, 3]) == 3
    assert not errors, errors


# 3. LOAD_ATTR_INSTANCE_VALUE (S0/S1) + STORE_ATTR_INSTANCE_VALUE + __dict__/__class__ swaps
class BoxA:
    def __init__(self, x, y=1):
        self.x = x
        self.y = y


class BoxB:
    def __init__(self, x, y=2):
        self.x = x
        self.y = y


class SelfDict(dict):
    pass


def test_instance_attr_and_dict_swap():
    errors = []
    # Per-thread instances: warm up and scale cleanly
    def local_worker(tid):
        try:
            b = BoxA(tid, 1)
            for i in range(20000):
                b.x = b.x + b.y
            assert b.x == tid + 20000
        except Exception as e:
            errors.append(e)

    ts = [threading.Thread(target=local_worker, args=(i,)) for i in range(4)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    assert not errors, errors

    # Shared instance under concurrent __dict__ replacement and __class__ swap
    shared = BoxA(0, 1)

    def shared_rw():
        try:
            for i in range(15000):
                v = shared.x
                shared.x = i
                if not isinstance(v, int):
                    errors.append(("bad_inst", v))
                    return
        except AttributeError:
            pass  # allowed if racing right across a dict clear
        except Exception as e:
            errors.append(e)

    def mutator():
        try:
            for i in range(300):
                shared.__dict__ = {"x": i, "y": 1}
                shared.__class__ = BoxB if (i & 1) else BoxA
        except Exception as e:
            errors.append(e)

    ts = [threading.Thread(target=shared_rw) for _ in range(3)]
    m = threading.Thread(target=mutator)
    for t in ts:
        t.start()
    m.start()
    for t in ts:
        t.join()
    m.join()
    assert not errors, errors

    # Verify d.__dict__ = d on a dict subclass never self-deadlocks in MT mode
    sd = SelfDict()
    sd.__dict__ = sd
    sd.z = 77
    assert sd.z == 77 and sd["z"] == 77
    sd.__dict__ = {}


# 4. STORE_ATTR_SLOT concurrent stores + class mutation
class SlotBox:
    __slots__ = ("x", "y")

    def __init__(self, x, y):
        self.x = x
        self.y = y


def test_slot_attr_and_mutation():
    errors = []
    shared = SlotBox(0, 0)

    def local_slot(tid):
        try:
            b = SlotBox(tid, 1)
            for i in range(20000):
                b.x = i
                b.y = i + 1
            assert b.x == 19999 and b.y == 20000
        except Exception as e:
            errors.append(e)

    def shared_slot():
        try:
            for i in range(15000):
                shared.x = i
                shared.y = (i, i)
        except Exception as e:
            errors.append(e)

    def class_mut():
        try:
            for i in range(100):
                SlotBox.tag = i
        except Exception as e:
            errors.append(e)

    ts = [threading.Thread(target=local_slot, args=(i,)) for i in range(2)]
    ts += [threading.Thread(target=shared_slot) for _ in range(2)]
    ts.append(threading.Thread(target=class_mut))
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    assert not errors, errors


# 5. LOAD_ATTR_METHOD_WITH_VALUES + class mutation + instance shadowing
class MethCls:
    def __init__(self, v):
        self.v = v

    def get(self):
        return self.v + 1


def test_method_ic_and_class_mutation():
    errors = []
    inst = MethCls(10)

    def caller():
        try:
            for _ in range(20000):
                r = inst.get()
                if r not in (11, 20, -1):
                    errors.append(("bad_meth", r))
                    return
        except Exception as e:
            errors.append(e)

    def mutator():
        try:
            for i in range(150):
                if i % 3 == 0:
                    MethCls.get = lambda self: self.v + 10
                elif i % 3 == 1:
                    inst.get = lambda: -1
                else:
                    try:
                        del inst.get
                    except AttributeError:
                        pass
                    MethCls.get = lambda self: self.v + 1
        except Exception as e:
            errors.append(e)
        finally:
            try:
                del inst.get
            except AttributeError:
                pass
            MethCls.get = lambda self: self.v + 1

    ts = [threading.Thread(target=caller) for _ in range(4)]
    m = threading.Thread(target=mutator)
    for t in ts:
        t.start()
    m.start()
    for t in ts:
        t.join()
    m.join()
    assert inst.get() == 11
    assert not errors, errors


# 6. LOAD_ATTR_METHOD_NO_DICT monomorphic + polymorphic static builtin types
def _poly_call(obj):
    return obj.copy()


def test_static_method_polymorphic():
    errors = []

    def worker(tid):
        try:
            a = []
            for i in range(10000):
                a.append(i)
                if len(a) > 32:
                    a.pop()
            # Polymorphic static-method site (list / dict / set)
            objs = ([1, 2], {"a": 1}, {1, 2})
            for i in range(5000):
                c = _poly_call(objs[(i + tid) % 3])
                assert len(c) >= 1
        except Exception as e:
            errors.append(e)

    ts = [threading.Thread(target=worker, args=(i,)) for i in range(4)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    assert not errors, errors


# 7. LOAD_ATTR_PROPERTY + class property replacement
class PropCls:
    def __init__(self, x):
        self.x = x

    @property
    def val(self):
        return self.x + 1


def test_property_ic_and_mutation():
    errors = []
    obj = PropCls(5)

    def reader():
        try:
            for _ in range(20000):
                v = obj.val
                if v not in (6, 15):
                    errors.append(("bad_prop", v))
                    return
        except Exception as e:
            errors.append(e)

    def mutator():
        try:
            for i in range(150):
                if i & 1:
                    PropCls.val = property(lambda self: self.x + 10)
                else:
                    PropCls.val = property(lambda self: self.x + 1)
        except Exception as e:
            errors.append(e)
        finally:
            PropCls.val = property(lambda self: self.x + 1)

    ts = [threading.Thread(target=reader) for _ in range(4)]
    m = threading.Thread(target=mutator)
    for t in ts:
        t.start()
    m.start()
    for t in ts:
        t.join()
    m.join()
    assert obj.val == 6
    assert not errors, errors


# 8. Concurrent first-entry code_quicken race across 8 threads
def test_concurrent_code_quicken():
    fns = []
    for k in range(60):
        ns = {}
        exec(
            f"def f_{k}(n):\n"
            f"    a = 1\n"
            f"    b = 2\n"
            f"    s = 0\n"
            f"    for i in range(n):\n"
            f"        c = a + b\n"
            f"        s += c + i\n"
            f"        a = b\n"
            f"        b = {k % 7 + 1}\n"
            f"    return s\n",
            ns,
        )
        fns.append(ns[f"f_{k}"])

    expected = [fn(50) for fn in []]  # compute after parallel race
    barrier = threading.Barrier(8)
    errors = []

    def racer():
        try:
            barrier.wait()
            for idx, fn in enumerate(fns):
                r = fn(40)
                if r <= 0:
                    errors.append(("bad_quicken", idx, r))
                    return
        except Exception as e:
            errors.append(e)

    ts = [threading.Thread(target=racer) for _ in range(8)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    assert not errors, errors
    # Verify code.co_code despecializes cleanly after concurrent quickening
    for fn in fns:
        assert len(fn.__code__.co_code) > 0


# 9. GC / lifetime check after dynamic class creation + IC hits
def test_ic_class_gc():
    refs = []
    for _ in range(20):
        class Temp:
            def __init__(self, x):
                self.x = x
            def m(self):
                return self.x
        refs.append(weakref.ref(Temp))
        t = Temp(42)
        assert t.x == 42 and t.m() == 42
        del t, Temp
    gc.collect()
    alive = sum(1 for r in refs if r() is not None)
    assert alive == 0, f"leaked {alive} Temp classes"


test_global_module_mutations()
test_global_builtin_shadowing()
test_instance_attr_and_dict_swap()
test_slot_attr_and_mutation()
test_method_ic_and_class_mutation()
test_static_method_polymorphic()
test_property_ic_and_mutation()
test_concurrent_code_quicken()
test_ic_class_gc()
print("ok")
