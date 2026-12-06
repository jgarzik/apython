"""Regression tests for code object line tables and coroutine protocol conformance fixes."""

import types
import warnings


def test_code_lnotab_and_empty_linetable():
    def f():
        x = 1
        return x

    with warnings.catch_warnings(record=True) as w:
        warnings.simplefilter("always")
        _ = f.__code__.co_lnotab
    assert any(issubclass(item.category, DeprecationWarning) for item in w), w

    empty = f.__code__.replace(co_linetable=b"")
    assert list(empty.co_lines()) == [], list(empty.co_lines())
    assert list(empty.co_positions()) == [], list(empty.co_positions())


def test_coroutine_not_iterable():
    async def foo():
        return 1

    coro = foo()
    try:
        for fn in (iter, list, tuple):
            try:
                fn(coro)
                assert False, f"expected TypeError for {fn}"
            except TypeError as exc:
                assert "not iterable" in str(exc), str(exc)
    finally:
        coro.close()


def test_yield_from_coroutine_in_plain_gen():
    async def bar():
        return 10

    coro = bar()
    try:
        def gen():
            yield from coro

        try:
            list(gen())
            assert False, "expected TypeError"
        except TypeError as exc:
            assert "cannot 'yield from' a coroutine object in a non-coroutine generator" in str(exc), str(exc)
    finally:
        coro.close()

    coro2 = bar()
    try:
        @types.coroutine
        def cgen():
            return (yield from coro2)

        g = cgen()
        try:
            g.send(None)
            assert False, "expected StopIteration"
        except StopIteration as exc:
            assert exc.value == 10
    finally:
        coro2.close()


def test_throw_on_exhausted_coroutine():
    async def c():
        return "spam"

    coro = c()
    try:
        coro.send(None)
        assert False
    except StopIteration as exc:
        assert exc.value == "spam"

    for fn in (lambda: coro.send(None), lambda: coro.throw(ValueError("wat"))):
        try:
            fn()
            assert False, "expected RuntimeError"
        except RuntimeError as exc:
            assert "cannot reuse already awaited coroutine" in str(exc), str(exc)
    coro.close()

    coro2 = c()
    it = iter(coro2.__await__())
    try:
        it.send(None)
        assert False
    except StopIteration as exc:
        assert exc.value == "spam"
    try:
        it.throw(ValueError("wat"))
        assert False, "expected RuntimeError from wrapper.throw"
    except RuntimeError as exc:
        assert "cannot reuse already awaited coroutine" in str(exc), str(exc)
    coro2.close()


def test_async_for_cause_chaining():
    class F:
        def __aiter__(self):
            return self

        def __anext__(self):
            return self

        def __await__(self):
            1 / 0

    async def main():
        async for _ in F():
            pass

    c = main()
    try:
        c.send(None)
        assert False, "expected TypeError"
    except TypeError as exc:
        assert "an invalid object from __anext__" in str(exc), str(exc)
        assert isinstance(exc.__cause__, ZeroDivisionError), repr(exc.__cause__)


def test_async_with_missing_aenter_message():
    class CM:
        def __aexit__(self, *args):
            pass

    async def foo():
        async with CM():
            pass

    c = foo()
    try:
        c.send(None)
        assert False, "expected TypeError"
    except TypeError as exc:
        msg = str(exc)
        assert msg == "'CM' object does not support the asynchronous context manager protocol", msg


if __name__ == "__main__":
    test_code_lnotab_and_empty_linetable()
    test_coroutine_not_iterable()
    test_yield_from_coroutine_in_plain_gen()
    test_throw_on_exhausted_coroutine()
    test_async_for_cause_chaining()
    test_async_with_missing_aenter_message()
    print("OK")
