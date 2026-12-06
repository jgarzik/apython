"""Regression tests for async generator syntax, lifecycle, aclose, and concurrency."""

import asyncio
import sys
import types


def test_return_value_in_async_gen_syntax():
    snippets = [
        "async def foo():\n    yield\n    return 123\n",
        "async def foo():\n    if 0:\n        yield\n    return 12\n",
    ]
    for code in snippets:
        try:
            compile(code, "<test>", "exec")
            assert False, f"expected SyntaxError for {code!r}"
        except SyntaxError as exc:
            assert "return" in str(exc) and "async generator" in str(exc), str(exc)


def test_writable_name_and_qualname():
    async def ag():
        yield 1

    g = ag()
    assert g.__name__ == "ag"
    assert ".ag" in g.__qualname__, g.__qualname__
    g.__name__ = "custom"
    g.__qualname__ = "pkg.custom"
    assert g.__name__ == "custom"
    assert g.__qualname__ == "pkg.custom"
    try:
        g.__name__ = 123
        assert False, "expected TypeError"
    except TypeError:
        pass
    try:
        del g.__qualname__
        assert False, "expected TypeError"
    except TypeError:
        pass


def test_just_started_non_none_send():
    async def gen():
        yield 123

    try:
        gen().__anext__().send(100)
        assert False, "expected TypeError"
    except TypeError as exc:
        assert "non-None value" in str(exc) and "async generator" in str(exc), str(exc)


def test_aclose_with_await_in_finally():
    done = 0

    async def foo():
        nonlocal done
        try:
            yield 1
            1 / 0
        finally:
            await asyncio.sleep(0)
            await asyncio.sleep(0)
            done += 1

    async def run():
        g = foo()
        assert await g.__anext__() == 1
        await g.aclose()

    asyncio.run(run())
    assert done == 1, done


def test_await_same_anext_twice():
    async def foo():
        yield 1
        yield 2

    async def run():
        g = foo()
        coro = g.__anext__()
        assert await coro == 1
        try:
            await coro
            assert False, "expected RuntimeError on second await"
        except RuntimeError as exc:
            assert "cannot reuse already awaited" in str(exc), str(exc)
        await g.aclose()

    asyncio.run(run())


def test_concurrent_asend_and_athrow():
    @types.coroutine
    def _async_yield(v):
        return (yield v)

    class MyExc(Exception):
        pass

    async def agenfn():
        try:
            yield
        except MyExc:
            pass
        while True:
            try:
                await _async_yield(None)
            except MyExc:
                pass

    agen = agenfn()
    try:
        agen.asend(None).send(None)
        assert False
    except StopIteration:
        pass

    gen = agen.athrow(MyExc)
    gen.throw(MyExc)

    if sys.version_info >= (3, 12, 5):
        gen2 = agen.asend(MyExc)
        try:
            gen2.throw(MyExc)
            assert False, "expected RuntimeError for concurrent asend.throw"
        except RuntimeError as exc:
            assert "anext(): asynchronous generator is already running" in str(exc), str(exc)
        try:
            gen2.send(None)
            assert False, "expected RuntimeError on reuse"
        except RuntimeError as exc:
            assert "cannot reuse already awaited __anext__()/asend()" in str(exc), str(exc)

        gen3 = agen.athrow(None)
        try:
            gen3.throw(MyExc)
            assert False, "expected RuntimeError for concurrent athrow(None).throw"
        except RuntimeError as exc:
            assert "athrow(): asynchronous generator is already running" in str(exc), str(exc)
        try:
            gen3.send(None)
            assert False, "expected RuntimeError on reuse"
        except RuntimeError as exc:
            assert "cannot reuse already awaited aclose()/athrow()" in str(exc), str(exc)


if __name__ == "__main__":
    test_return_value_in_async_gen_syntax()
    test_writable_name_and_qualname()
    test_just_started_non_none_send()
    test_aclose_with_await_in_finally()
    test_await_same_anext_twice()
    test_concurrent_asend_and_athrow()
    print("OK")
