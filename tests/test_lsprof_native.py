import cProfile
import gc
import sys
import _lsprof


# 1. Module, structseq types, and sys.monitoring integration
assert hasattr(_lsprof, "Profiler")
p = _lsprof.Profiler()
assert sys.monitoring.get_tool(sys.monitoring.PROFILER_ID) is None
p.enable()
assert sys.monitoring.get_tool(sys.monitoring.PROFILER_ID) == "cProfile"

# Second concurrent profiler raises ValueError
p2 = _lsprof.Profiler()
try:
    p2.enable()
    raise AssertionError("expected ValueError")
except ValueError as e:
    assert "active" in str(e).lower()

def fact(n):
    return 1 if n <= 1 else n * fact(n - 1)

assert fact(5) == 120
p.disable()
assert sys.monitoring.get_tool(sys.monitoring.PROFILER_ID) is None

stats = p.getstats()
assert stats
entry = [e for e in stats if getattr(e.code, "co_name", None) == "fact"][0]
assert isinstance(entry, _lsprof.profiler_entry)
assert isinstance(entry, tuple) and len(entry) == 6
assert entry.callcount == 5 and entry.reccallcount == 4
assert isinstance(entry.calls, list) and len(entry.calls) == 1
sub = entry.calls[0]
assert isinstance(sub, _lsprof.profiler_subentry)
assert isinstance(sub, tuple) and len(sub) == 5
assert sub.code is entry.code
assert sub.callcount == 4 and sub.reccallcount == 3

p.clear()
assert p.getstats() == []


# 2. Callback arity checks (gh-126220, fixed in CPython 3.12.8+)
if sys.version_info >= (3, 12, 8):
    for prof in (_lsprof.Profiler(), cProfile.Profile()):
        for name in (
            "_pystart_callback",
            "_pyreturn_callback",
            "_ccall_callback",
            "_creturn_callback",
        ):
            try:
                getattr(prof, name)()
                raise AssertionError(f"{name} should raise TypeError")
            except TypeError:
                pass


# 3. Custom timer with timeunit + bad counter + evil timer disabling/clearing
ticks = 0
def my_timer():
    global ticks
    ticks += 10
    return ticks

p3 = _lsprof.Profiler(my_timer, 0.001)
p3.enable()
fact(3)
p3.disable()
e3 = [e for e in p3.getstats() if getattr(e.code, "co_name", None) == "fact"][0]
assert e3.callcount == 3 and e3.reccallcount == 2
assert e3.totaltime > 0.0 and e3.inlinetime > 0.0

unraisables = []
old_hook = sys.unraisablehook
sys.unraisablehook = lambda a: unraisables.append(a.exc_type)
try:
    bad = _lsprof.Profiler(lambda: int)
    bad.enable()
    bad.disable()
    assert TypeError in unraisables, unraisables

    if sys.version_info >= (3, 12, 5):
        # gh-120289: disabling/clearing profiler inside external timer (CPython 3.12.5+)
        class EvilTimer:
            def __init__(self, op):
                self.op = op
                self.n = 0
            def __call__(self):
                self.n += 1
                if self.n == 1:
                    getattr(evil, self.op)()
                return self.n

        for op in ("disable", "clear"):
            unraisables.clear()
            evil = _lsprof.Profiler(EvilTimer(op))
            evil.enable()
            (lambda: None)()
            evil.disable()
            evil.clear()
            assert RuntimeError in unraisables, (op, unraisables)
finally:
    sys.unraisablehook = old_hook


# 4. Subclassing & GC cycle collection
class SubProf(_lsprof.Profiler):
    pass

sp = SubProf(lambda: 1.0)
sp.cycle = sp
del sp
gc.collect()

print("OK")
