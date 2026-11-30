# PyTraceMalloc_Track / Untrack, reached through _testcapi: traces kept per
# (domain, address), beside the allocator's own domain-0 blocks.
import tracemalloc
import _testcapi

DOMAIN = 5
obj = object()
ptr = id(obj)


def domain_size(domain):
    snap = tracemalloc.take_snapshot().filter_traces(
        [tracemalloc.DomainFilter(True, domain)])
    return sum(t.size for t in snap.traces)


def track(size):
    _testcapi.tracemalloc_track(DOMAIN, ptr, size)   # the line recorded


# Not tracing: both entries refuse, and there is no traceback.
for call, args in ((_testcapi.tracemalloc_track, (DOMAIN, ptr, 10)),
                   (_testcapi.tracemalloc_untrack, (DOMAIN, ptr))):
    try:
        call(*args)
    except RuntimeError as e:
        print("refused:", e)
print(_testcapi.tracemalloc_get_traceback(DOMAIN, ptr))

tracemalloc.start(4)
track(123)
tb = _testcapi.tracemalloc_get_traceback(DOMAIN, ptr)
print(len(tb), tb[0][1] == track.__code__.co_firstlineno + 1)
print(domain_size(DOMAIN))

# The same address in another domain is another trace.
_testcapi.tracemalloc_track(DOMAIN + 1, ptr, 7)
print(domain_size(DOMAIN), domain_size(DOMAIN + 1))

# A second track replaces the first.
track(50)
print(domain_size(DOMAIN))

_testcapi.tracemalloc_untrack(DOMAIN, ptr)
_testcapi.tracemalloc_untrack(DOMAIN, ptr)       # absent: not an error
print(_testcapi.tracemalloc_get_traceback(DOMAIN, ptr), domain_size(DOMAIN))
print(domain_size(DOMAIN + 1))

# The domain-0 trace of the object itself is untouched by any of that.
print(tracemalloc.get_object_traceback(obj) is None)

_testcapi.test_pymem_alloc0()

# gh-128679's race, spelled out (the oracle predates the _testcapi helper):
# stop() while other threads track and untrack.
import threading


def worker():
    try:
        _testcapi.tracemalloc_track(123, 10, 1)
        _testcapi.tracemalloc_untrack(123, 10)
    except RuntimeError:
        pass


threads = [threading.Thread(target=worker) for _ in range(50)]
for t in threads:
    t.start()
tracemalloc.stop()
for t in threads:
    t.join()
print(tracemalloc.is_tracing(), _testcapi.tracemalloc_get_traceback(123, 10))
