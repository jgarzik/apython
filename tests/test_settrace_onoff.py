# Switching tracing on and off: what the first event after sys.settrace() is,
# and whose tracing a failing trace function ends.
import sys
import threading


# --- sys.settrace() called part-way through a line, in a frame that already
# has a local trace function: the next 'line' event is the NEXT line.  This
# runs first, while nothing has been traced yet in the process.
def rearm_loop():
    seen = []
    i = 0
    while i < 2:
        f = sys._getframe()
        def tr(frame, event, arg, cur=i):
            if frame is f and event == 'line':
                seen.append((cur, frame.f_lineno - f.f_code.co_firstlineno))
                sys.settrace(None)
            return tr
        f.f_trace = tr
        sys.settrace(tr)
        i += 1
    return seen

print("first line event after settrace:", rearm_loop())


# --- A trace function that raises turns tracing off for ITS thread only: the
# other threads go on being traced, and the thread that lost its trace
# function can install another.
def work(n):
    total = 0
    for i in range(n):
        total += i
    return total


def count_events(fn, *args):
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
    return seen.count("call"), seen.count("line") > 3, seen.count("return")


failed = threading.Event()
resume = threading.Event()
result = {}


def steady():
    # Traces work() before and after the other thread's trace function fails.
    seen = []

    def tracer(frame, event, arg):
        if frame.f_code is work.__code__:
            seen.append(event)
        return tracer

    sys.settrace(tracer)
    work(5)
    before = len(seen)
    resume.set()
    failed.wait()
    work(5)
    sys.settrace(None)
    result["steady"] = (before > 5, len(seen) == 2 * before)


def failing():
    def bad(frame, event, arg):
        raise ValueError("trace function failed")

    resume.wait()
    sys.settrace(bad)
    try:
        work(3)
        result["failing"] = "no error"
    except ValueError as e:
        result["failing"] = str(e)
    result["after"] = sys.gettrace()
    failed.set()


a = threading.Thread(target=steady)
b = threading.Thread(target=failing)
a.start(); b.start()
a.join(); b.join()
print("failing thread:", result["failing"], result["after"])
print("steady thread traced before, and as much again after:", result["steady"])

# The main thread: fail once, then trace normally, then run untraced.
def bad(frame, event, arg):
    raise KeyError("again")

sys.settrace(bad)
try:
    work(3)
except KeyError as e:
    print("main:", e, sys.gettrace())
print(count_events(work, 5))
print(sys.gettrace(), work(100))
