"""What is said at exit about gc.garbage, and the lists' lifetimes."""
import gc
import subprocess
import sys

BODY = """
import gc
class X:
    def __repr__(self): return "<X>"
gc.garbage.append(X())
gc.garbage.append("q")
gc.set_debug(%s)
"""


def run(label, code, *flags):
    r = subprocess.run([sys.executable, *flags, "-c", code],
                       capture_output=True, text=True)
    print(label, r.returncode, r.stdout, r.stderr, sep="|")


for debug in ("0", "gc.DEBUG_UNCOLLECTABLE", "gc.DEBUG_SAVEALL"):
    run(debug, BODY % debug, "-Wd")
    run(debug + " quiet", BODY % debug)
    run(debug + " error", BODY % debug, "-We")
run("empty", "import gc", "-Wd")
run("bad repr", """
import gc, sys
class B:
    def __repr__(self): raise ValueError("no")
sys.unraisablehook = lambda a: print(a.exc_type.__name__, type(a.object).__name__)
gc.garbage.append(B())
gc.set_debug(gc.DEBUG_UNCOLLECTABLE)
""")
run("bad repr, default hook", """
import gc, sys
class B:
    def __repr__(self): raise ValueError("no")
gc.garbage.append(B())
gc.set_debug(gc.DEBUG_UNCOLLECTABLE)

# What the default hook puts before the exception.
seen = []
sys.unraisablehook = seen.append
class D:
    def __del__(self): 1/0
D()
sys.unraisablehook = sys.__unraisablehook__
for obj in (None, 5):
    for msg in (None, "text"):
        sys.__unraisablehook__(type(seen[0])((KeyError, KeyError("k"), None, msg, obj)))
""")


# The collector goes on using the lists a program deleted or replaced.
def cycles(n):
    for _ in range(n):
        x = []
        x.append(x)


gc.disable()        # only the collections asked for are to be seen
garbage, calls = gc.garbage, []
gc.callbacks.append(lambda phase, info: calls.append(phase))
del gc.garbage, gc.callbacks
keep = [[i] for i in range(200)]
gc.collect()
print(calls, len(garbage))
gc.garbage = gc.callbacks = None
gc.set_debug(gc.DEBUG_SAVEALL)
cycles(3)
gc.collect()
gc.set_debug(0)
print(calls, len(garbage) >= 3)
del garbage[:]

run("deleted", """
import gc
del gc.garbage, gc.callbacks
filler = [[i] for i in range(500)]
gc.set_debug(gc.DEBUG_SAVEALL)
x = []; x.append(x); del x
gc.collect()
gc.set_debug(0)
print(len(filler), filler[0], filler[499])
""")
