import os
import sys
import threading
import tracemalloc as traces


def allocate(size):
    return b'x' * size


traces.start(3)
traces.clear_traces()
block = allocate(65536)
traceback = traces.get_object_traceback(block)
print(traceback[-1].filename.endswith("test_tracemalloc.py"), len(traceback) >= 2)
print(any(trace.size == sys.getsizeof(block) and
          trace.traceback[-1] == traceback[-1]
          for trace in traces.take_snapshot().traces))
current, peak = traces.get_traced_memory()
print(peak >= current >= len(block))
del block
print(traces.get_traced_memory()[0] < current)

result = []


def worker():
    block = allocate(5000)
    filename = traces.get_object_traceback(block)[-1].filename
    result.append(filename.endswith("test_tracemalloc.py"))


thread = threading.Thread(target=worker)
thread.start()
thread.join()
print(result)

pid = os.fork()
if pid == 0:
    block = allocate(10000)
    os._exit(0 if traces.get_object_traceback(block) else 1)
print(os.waitpid(pid, 0)[1])
traces.clear_traces()
print(traces.get_traced_memory())
traces.stop()
print(traces.is_tracing(), traces.get_traced_memory())
