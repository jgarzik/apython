# Regression tests for concurrency races and lock-order issues audited under
# Valgrind Helgrind:
#  1. Concurrent memoryview slicing/release (no nested mv -> mbuf locks).
#  2. Concurrent container bool()/len() vs mutation (list, dict, set, bytearray).
#  3. Concurrent gc.collect() + allocations (locked shard count reset & gen1/2).
#  4. Short-lived thread teardown while main thread executes bytecode (no
#     spurious dispatch-table writes in eval_hooks_set_locked).
#  5. Concurrent module global updates vs LOAD_GLOBAL_MODULE IC reads.
import gc
import threading

errors = []


def run_group(fn, n=4):
    ts = [threading.Thread(target=fn, args=(i,)) for i in range(n)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    assert not errors, errors


# 1. Concurrent memoryview slicing and release sharing one managed buffer
buf = bytearray(range(64))


def mv_worker(tid):
    try:
        base = memoryview(buf)
        for i in range(80):
            s = base[i % 16 : (i % 16) + 16]
            s2 = s[2:10]
            assert len(s2) == 8
            s2.release()
            s.release()
        base.release()
    except BaseException as exc:
        errors.append(("mv", tid, repr(exc)))


run_group(mv_worker, 4)
print("mv_lock_order ok")

# 2. Concurrent bool() and len() alongside mutation on list/dict/set/bytearray
shared_list = []
shared_dict = {}
shared_set = set()
shared_ba = bytearray()


def container_worker(tid):
    try:
        if tid & 1:
            for i in range(150):
                shared_list.append(i)
                shared_dict[i & 31] = i
                shared_set.add(i & 31)
                shared_ba.append(i & 255)
                if i % 3 == 0:
                    try:
                        shared_list.pop()
                    except IndexError:
                        pass
                    shared_dict.pop(i & 31, None)
                    shared_set.discard(i & 31)
                    try:
                        shared_ba.pop()
                    except IndexError:
                        pass
        else:
            for _ in range(250):
                _ = bool(shared_list)
                _ = len(shared_list)
                _ = len(shared_dict)
                _ = len(shared_set)
                _ = len(shared_ba)
    except BaseException as exc:
        errors.append(("container", tid, repr(exc)))


run_group(container_worker, 4)
print("container_len_bool ok")

# 3. Concurrent gc.collect() alongside allocations
def gc_worker(tid):
    try:
        for i in range(12):
            a = []
            a.append(a)
            del a
            if (tid + i) % 3 == 0:
                gc.collect(0)
            if (tid + i) % 5 == 0:
                gc.collect()
    except BaseException as exc:
        errors.append(("gc", tid, repr(exc)))


run_group(gc_worker, 4)
print("gc_shard_counters ok")

# 4. Short-lived thread starts/exits while main thread runs tight bytecode loop
def noop(_tid):
    pass


ts = [threading.Thread(target=noop, args=(i,)) for i in range(8)]
for t in ts:
    t.start()
total = 0
for i in range(2000):
    total += i
for t in ts:
    t.join()
assert total == 1999000
print("thread_teardown_dispatch ok")

# 5. Concurrent module global update vs IC reads
HOT_GLOBAL = (1, 2)


def global_worker(tid):
    global HOT_GLOBAL
    try:
        if tid == 0:
            for i in range(200):
                HOT_GLOBAL = (i, i + 1)
        else:
            for _ in range(600):
                v = HOT_GLOBAL
                assert isinstance(v, tuple) and v[1] == v[0] + 1
    except BaseException as exc:
        errors.append(("global", tid, repr(exc)))


run_group(global_worker, 4)
print("global_ic_update ok")

# 6. Foreign C pthread FFI callback + parallel qsort callbacks
import ctypes
import ctypes.util

libc = ctypes.CDLL(ctypes.util.find_library("c") or "libc.so.6")
CMPFUNC = ctypes.CFUNCTYPE(
    ctypes.c_int, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int)
)
libc.qsort.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_size_t, CMPFUNC]
libc.qsort.restype = None


def ffi_qsort_worker(tid):
    try:
        @CMPFUNC
        def cmp_int(pa, pb):
            a, b = pa[0], pb[0]
            return (a > b) - (a < b)

        arr_t = ctypes.c_int * 16
        for r in range(5):
            data = [((i * 19 + tid * 7 + r) & 63) for i in range(16)]
            buf = arr_t(*data)
            libc.qsort(buf, 16, ctypes.sizeof(ctypes.c_int), cmp_int)
            assert [buf[i] for i in range(16)] == sorted(data)
    except BaseException as exc:
        errors.append(("ffi_qsort", tid, repr(exc)))


run_group(ffi_qsort_worker, 2)

THREAD_FN = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p)
libc.pthread_create.argtypes = [
    ctypes.POINTER(ctypes.c_ulong),
    ctypes.c_void_p,
    THREAD_FN,
    ctypes.c_void_p,
]
libc.pthread_create.restype = ctypes.c_int
libc.pthread_join.argtypes = [ctypes.c_ulong, ctypes.POINTER(ctypes.c_void_p)]
libc.pthread_join.restype = ctypes.c_int

foreign_res = []
foreign_lock = threading.Lock()


@THREAD_FN
def foreign_cb(_arg):
    s = sum(i * i for i in range(50))
    with foreign_lock:
        foreign_res.append(s)
    return None


tids = []
for _ in range(2):
    tid = ctypes.c_ulong(0)
    assert libc.pthread_create(ctypes.byref(tid), None, foreign_cb, None) == 0
    tids.append(tid)
for tid in tids:
    assert libc.pthread_join(tid, None) == 0
assert foreign_res == [sum(i * i for i in range(50))] * 2
print("ffi_foreign_cb ok")
