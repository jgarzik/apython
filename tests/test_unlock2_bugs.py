"""Reproducing tests for Unlocker 2: crash/import blockers, AST __match_args__, and gen/coro semantics."""
import ast
import asyncio
import bz2
import threading


# 1. classmethod(property).__func__ must not invoke property.__get__
class _CMProp:
    @classmethod
    @property
    def p(cls):
        return cls.a

v = _CMProp.__dict__["p"]
assert isinstance(v.__func__, property), type(v.__func__)
print("cm_prop_ok")


# 2. Invalid bytecode opcode (including 229 = 0xe5 colliding with internal IC) -> SystemError
def _dummy():
    pass

_dummy.__code__ = _dummy.__code__.replace(co_code=b"\xe5" + _dummy.__code__.co_code[1:])
try:
    _dummy()
    assert False, "expected SystemError"
except SystemError as e:
    assert "unknown opcode 229" in str(e), str(e)
print("invalid_op_ok")


# 3. Nested function co_consts ordering (test_dis fodder)
def _outer(a=1, b=2):
    def _f(c=3, d=4):
        def _inner(e=5, f=6):
            return (a, b, c, d, e, f)
        return _inner
    return _f

_cf = _outer.__code__.co_consts[1]
assert hasattr(_cf, "co_firstlineno"), type(_cf)
_ci = _cf.co_consts[1]
assert hasattr(_ci, "co_firstlineno"), type(_ci)
print("dis_consts_ok")


# 4. AST __match_args__
assert ast.Assign.__match_args__ == ast.Assign._fields
assert ast.Name.__match_args__ == ast.Name._fields
tree = ast.parse("x = 42")
match tree.body[0]:
    case ast.Assign([ast.Name(name)], ast.Constant(val)):
        assert name == "x" and val == 42
    case _:
        assert False, "AST positional match failed"
print("ast_match_ok")


# 5. Generator & coroutine semantics
def _g_send():
    x = yield 1
    yield x

g = _g_send()
try:
    g.send(1)
    assert False, "expected TypeError"
except TypeError as e:
    assert "just-started generator" in str(e), str(e)

def _g_stop():
    raise StopIteration("boom")
    yield 1

try:
    next(_g_stop())
    assert False, "expected RuntimeError"
except RuntimeError as e:
    assert "generator raised StopIteration" in str(e), str(e)
    assert isinstance(e.__cause__, StopIteration)

async def _c_done():
    return 7

c = _c_done()
try:
    c.send(None)
except StopIteration as e:
    assert e.value == 7
try:
    c.send(None)
    assert False, "expected RuntimeError"
except RuntimeError as e:
    assert "cannot reuse already awaited coroutine" in str(e), str(e)

async def _c_stop():
    raise StopIteration("cboom")

c2 = _c_stop()
try:
    c2.send(None)
    assert False, "expected RuntimeError"
except RuntimeError as e:
    assert "coroutine raised StopIteration" in str(e), str(e)
    assert isinstance(e.__cause__, StopIteration)

async def _c_nonnone():
    return 1

c3 = _c_nonnone()
try:
    c3.send(123)
    assert False, "expected TypeError"
except TypeError as e:
    assert "just-started coroutine" in str(e), str(e)
c3.close()

class _BadAwait:
    def __init__(self):
        self.c = _c_done()
    def __await__(self):
        return self.c

_ba_obj = _BadAwait()
async def _run_bad_await():
    await _ba_obj

ba = _run_bad_await()
try:
    ba.send(None)
    assert False, "expected TypeError"
except TypeError as e:
    assert "__await__() returned a coroutine" in str(e), str(e)
finally:
    _ba_obj.c.close()

print("gen_coro_ok")


# 6. Custom async iterator with aiter() and anext(it[, default])
class _MyAIter:
    def __init__(self, items):
        self._it = iter(items)
    def __aiter__(self):
        return self
    async def __anext__(self):
        try:
            return next(self._it)
        except StopIteration:
            raise StopAsyncIteration

async def _test_aiter_anext():
    ai = aiter(_MyAIter([10, 20]))
    assert await anext(ai) == 10
    assert await anext(ai, 99) == 20
    assert await anext(ai, 99) == 99

asyncio.run(_test_aiter_anext())
print("aiter_anext_ok")


# 7. bz2 concurrent threading on shared BZ2File
payload = b"hello world " * 5000
compressed = bz2.compress(payload)
import io
f = bz2.BZ2File(io.BytesIO(compressed), "rb")
chunks = []
lock = threading.Lock()
def _reader():
    while True:
        d = f.read(128)
        if not d:
            break
        with lock:
            chunks.append(d)

threads = [threading.Thread(target=_reader) for _ in range(4)]
for t in threads:
    t.start()
for t in threads:
    t.join()
assert len(b"".join(chunks)) == len(payload)
print("bz2_thread_ok")
