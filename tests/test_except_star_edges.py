import sys
import textwrap

# 1. sys.exception() inside except* sees the matched subgroup
try:
    raise ExceptionGroup("mmu", [OSError("os"), BlockingIOError("io")])
except* BlockingIOError:
    e1 = sys.exception()
    assert isinstance(e1, ExceptionGroup) and len(e1.exceptions) == 1
    assert isinstance(e1.exceptions[0], BlockingIOError)
except* OSError:
    e2 = sys.exception()
    assert isinstance(e2, ExceptionGroup) and len(e2.exceptions) == 1
    assert isinstance(e2.exceptions[0], OSError)

# 2. Bare raise inside except* re-raises only the matched subgroup
try:
    try:
        raise ValueError(42)
    except* ValueError:
        raise
except ExceptionGroup as eg:
    assert eg.message == ""
    assert len(eg.exceptions) == 1 and isinstance(eg.exceptions[0], ValueError)

try:
    try:
        raise ExceptionGroup("eg", [TypeError(1), ValueError(2), OSError(3)])
    except* TypeError:
        raise
    except* ValueError:
        pass
except ExceptionGroup as eg:
    assert eg.message == "eg"
    assert [type(x) for x in eg.exceptions] == [TypeError, OSError]

# 3. Bare raise across multiple except* clauses merges back into original structure
try:
    try:
        raise ExceptionGroup("eg", [TypeError(1), ValueError(2), OSError(3)])
    except* TypeError:
        raise
    except* ValueError:
        raise
except ExceptionGroup as eg:
    assert eg.message == "eg"
    assert [type(x) for x in eg.exceptions] == [TypeError, ValueError, OSError]

# 4. Raising a new exception in except* wraps in ExceptionGroup("", [new, remaining])
#    and sets new.__context__ to the matched subgroup
orig = ExceptionGroup("eg", [ValueError(1), OSError(2)])
try:
    try:
        raise orig
    except* OSError:
        raise TypeError(3)
except ExceptionGroup as eg:
    assert eg.message == "", repr(eg.message)
    assert len(eg.exceptions) == 2
    assert isinstance(eg.exceptions[0], TypeError)
    ctx = eg.exceptions[0].__context__
    assert isinstance(ctx, ExceptionGroup) and ctx.message == "eg"
    assert len(ctx.exceptions) == 1 and isinstance(ctx.exceptions[0], OSError)
    rem = eg.exceptions[1]
    assert isinstance(rem, ExceptionGroup) and rem.message == "eg"
    assert len(rem.exceptions) == 1 and isinstance(rem.exceptions[0], ValueError)

# 5. Falsy ExceptionGroup subclass with bare raise
class FalsyEG(ExceptionGroup):
    def derive(self, excs):
        return FalsyEG(self.message, excs)
    def __bool__(self):
        return False

try:
    try:
        raise FalsyEG("eg", [TypeError(1), ValueError(2)])
    except* TypeError as e:
        tes = e
        raise
    except* ValueError as e:
        ves = e
except Exception as e:
    exc = e

assert isinstance(exc, FalsyEG) and len(exc.exceptions) == 1
assert isinstance(tes, FalsyEG) and len(tes.exceptions) == 1
assert isinstance(ves, FalsyEG) and len(ves.exceptions) == 1

# 6. ExceptionGroup subclass whose split() returns a tuple of length > 2
class WeirdEG(ExceptionGroup):
    def split(self, *args):
        return super().split(*args) + ("anything", 123456, None)

try:
    raise WeirdEG("eg", [OSError(123), ValueError(456)])
except* OSError as e:
    oeg = e
except* ValueError as e:
    veg = e
assert len(oeg.exceptions) == 1 and isinstance(oeg.exceptions[0], OSError)
assert len(veg.exceptions) == 1 and isinstance(veg.exceptions[0], ValueError)

# 7. break/continue inside except* reported before return outside function in finally
src = textwrap.dedent("""\
    for i in range(5):
        try:
            pass
        except* Exception as e:
            if i == 2:
                break
        finally:
            return 0
""")
try:
    compile(src, "<string>", "exec")
except SyntaxError as e:
    assert "cannot appear in an except* block" in str(e), str(e)
else:
    raise AssertionError("expected SyntaxError")

print("OK")
