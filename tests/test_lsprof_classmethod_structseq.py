# 1. cProfile/pstats must normalize bound classmethod_descriptors (such as
#    super().__init_subclass__) to descriptive strings rather than storing the
#    raw descriptor object in profiler_entry.code.
# 2. structseq field access (both LOAD_ATTR and getattr()) must return field
#    values as-is without invoking the descriptor protocol on them.
import _lsprof
import cProfile
import pstats

# structseq storing descriptors: LOAD_ATTR and getattr must not invoke __get__
d = object.__dict__["__init_subclass__"]
p = property(lambda self: 999)
f = lambda self: 42
for val in (d, p, f):
    e = _lsprof.profiler_entry((val, 1, 0, 0.0, 0.0, None))
    assert e.code is val, (type(e.code), type(val))
    assert getattr(e, "code") is val, (type(getattr(e, "code")), type(val))
    assert e[0] is val

# cProfile + pstats across super().__init_subclass__
pr = cProfile.Profile()
pr.enable()


class A:
    def __init_subclass__(cls, **kw):
        super().__init_subclass__(**kw)


class B(A):
    pass


pr.disable()
for e in pr.getstats():
    assert isinstance(e.code, str) or hasattr(e.code, "co_filename"), (
        type(e.code), repr(e.code)
    )
stats = pstats.Stats(pr)
assert stats.total_calls > 0
print("OK")
