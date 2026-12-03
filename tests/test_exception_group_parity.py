"""Regression tests for BaseExceptionGroup/ExceptionGroup parity."""

# 1. set is not a sequence (must raise TypeError)
try:
    ExceptionGroup("bad", {ValueError(1)})
    assert False, "expected TypeError for set"
except TypeError as e:
    assert "second argument (exceptions) must be a sequence" in str(e)

# 2. ExceptionGroup subclass and (BaseExceptionGroup, Exception) subclass refuse BaseExceptions
class MyEG(ExceptionGroup):
    pass

class MyBEGE(BaseExceptionGroup, ValueError):
    pass

for cls, name in ((MyEG, "MyEG"), (MyBEGE, "MyBEGE")):
    try:
        cls("eg", [ValueError(1), KeyboardInterrupt(2)])
        assert False, f"expected TypeError for {name}"
    except TypeError as e:
        assert f"Cannot nest BaseExceptions in '{name}'" in str(e), str(e)

# 3. split() and subgroup() passthrough returns self by identity
eg = ExceptionGroup("simple", [ValueError(1), TypeError(2), ValueError(3)])
for T in (BaseException, Exception, BaseExceptionGroup, ExceptionGroup):
    assert eg.subgroup(T) is eg
    m, r = eg.split(T)
    assert m is eg and r is None

# 4. split() and subgroup() with callable predicates
assert eg.subgroup(lambda e: True) is eg
assert eg.subgroup(lambda e: False) is None
m, r = eg.split(lambda e: True)
assert m is eg and r is None
m, r = eg.split(lambda e: False)
assert m is None and r is not None and len(r.exceptions) == 3

m, r = eg.split(lambda e: isinstance(e, ValueError))
assert [type(x) for x in m.exceptions] == [ValueError, ValueError]
assert [type(x) for x in r.exceptions] == [TypeError]
sub = eg.subgroup(lambda e: isinstance(e, TypeError))
assert [type(x) for x in sub.exceptions] == [TypeError]

# 5. Nested group matching by group subclass returns matched subgroup intact
nested = ExceptionGroup("outer", [MyEG("inner", [ValueError(1), TypeError(2)]), ValueError(3)])
m, r = nested.split(MyEG)
assert len(m.exceptions) == 1 and isinstance(m.exceptions[0], MyEG)
assert len(m.exceptions[0].exceptions) == 2
assert len(r.exceptions) == 1 and isinstance(r.exceptions[0], ValueError)

# 6. Bad condition types raise TypeError
for bad in ("bad", OSError("inst"), [OSError], (OSError, 42), int):
    try:
        eg.split(bad)
        assert False, f"expected TypeError for {bad!r}"
    except TypeError:
        pass
    try:
        eg.subgroup(bad)
        assert False, f"expected TypeError for {bad!r}"
    except TypeError:
        pass

# 7. Deep recursion in split/subgroup raises RecursionError
deep = TypeError(1)
for _ in range(10000):
    deep = ExceptionGroup("eg", [deep])
try:
    deep.split(TypeError)
    assert False, "expected RecursionError in split"
except RecursionError:
    pass
try:
    deep.subgroup(TypeError)
    assert False, "expected RecursionError in subgroup"
except RecursionError:
    pass

print("OK")
