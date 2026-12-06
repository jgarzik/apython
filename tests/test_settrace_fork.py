# sys.settrace across os.fork(): the child inherits the dispatch tables at
# whatever instant the fork was taken, and rebuilds them from its own state.
import os
import sys
import threading
import warnings

# CPython warns about fork() in a multi-threaded process; that is the case
# under test.
warnings.simplefilter("ignore", DeprecationWarning)


def run_child(body):
    """Fork, run body() in the child, and return its exit status."""
    sys.stdout.flush()
    pid = os.fork()
    if pid == 0:
        try:
            body()
        except BaseException as e:           # never unwind into the parent's code
            os.write(2, ("child failed: %r\n" % (e,)).encode())
            os._exit(1)
        os._exit(0)
    return os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])


def work(n):
    total = 0
    for i in range(n):
        total += i * 2
    return total


def count_lines(fn, *args):
    seen = []

    def tracer(frame, event, arg):
        if frame.f_code is fn.__code__:
            seen.append(event)
        return tracer

    sys.settrace(tracer)
    try:
        fn(*args)
    finally:
        sys.settrace(None)
    return seen.count("call"), seen.count("line") > 0, seen.count("return")


# 1. A child forked while the parent is not tracing runs untraced, and can
#    start and stop tracing of its own.
def child_plain():
    assert sys.gettrace() is None
    assert work(100) == 9900
    assert count_lines(work, 5) == (1, True, 1)
    assert sys.gettrace() is None
    assert work(100) == 9900

print("plain:", run_child(child_plain))


# 2. A child forked while the parent IS tracing keeps the forking thread's
#    trace function, and loses it cleanly.
def child_traced():
    assert sys.gettrace() is not None
    assert work(50) == 2450
    sys.settrace(None)
    assert work(50) == 2450
    assert count_lines(work, 5) == (1, True, 1)

events = []
def parent_tracer(frame, event, arg):
    events.append(event)
    return parent_tracer

sys.settrace(parent_tracer)
status = run_child(child_traced)
sys.settrace(None)
print("traced:", status, len(events) > 0)


# 3. A child forked from an untraced thread while ANOTHER thread is tracing
#    sees no tracing at all: the other thread did not survive the fork.
ready = threading.Event()
done = threading.Event()

def tracing_thread():
    sys.settrace(lambda f, e, a: None)
    ready.set()
    done.wait()
    sys.settrace(None)

t = threading.Thread(target=tracing_thread)
t.start()
ready.wait()
print("other thread tracing:", run_child(child_plain))
done.set()
t.join()


# 4. Forks taken while another thread turns tracing on and off as fast as it
#    can.  Whatever instant each child inherits, it must run bytecode.
stop = threading.Event()

def toggler():
    f = lambda frame, event, arg: None
    while not stop.is_set():
        sys.settrace(f)
        sys.settrace(None)

t = threading.Thread(target=toggler)
t.start()
bad = 0
for _ in range(40):
    if run_child(child_plain) != 0:
        bad += 1
stop.set()
t.join()
print("forks during toggling, failed:", bad)

assert sys.gettrace() is None
print(work(1000))
