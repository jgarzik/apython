"""Generator, yield from, and asyncgen VM edge cases."""

import contextlib
import sys
import types
import weakref


# 1. Exhausted generator/yield-from must not reuse stale gi_return_value on subsequent next()
def test_stale_return_value():
    def inner():
        yield "first"

    def outer():
        try:
            yield from inner()
        except BaseException:
            return "returned"

    for exc_cls in (StopIteration, BaseException, Exception):
        g = outer()
        assert next(g) == "first"
        try:
            g.throw(exc_cls())
            assert False
        except StopIteration as e:
            v1 = e.value
        try:
            next(g)
            assert False
        except StopIteration as e:
            v2 = e.value
        print("stale_ret", exc_cls.__name__, v1, v2)

    # 2-arg next(gen, default) must also clear gi_return_value on exhaustion
    def gen_ret():
        if False:
            yield
        return 42

    g = gen_ret()
    d = next(g, "def")
    try:
        next(g)
        v3 = "NO_STOP"
    except StopIteration as e:
        v3 = e.value
    print("next_2arg_clear:", d, v3)


test_stale_return_value()


# 2. yield from custom iterator returning a value via StopIteration(val)
def test_custom_iter_return():
    class MyIter:
        def __iter__(self):
            return self

        def __next__(self):
            raise StopIteration(42)

    ret = None

    def gen():
        nonlocal ret
        ret = yield from MyIter()

    list(gen())
    print("custom_iter_return:", ret)


test_custom_iter_return()


# 3. yield from subiterator with broken __getattr__
def test_broken_getattr():
    class Broken:
        def __iter__(self):
            return self

        def __next__(self):
            return 1

        def __getattr__(self, attr):
            1 / 0

    def g():
        yield from Broken()

    seen = []
    orig = sys.unraisablehook
    sys.unraisablehook = lambda u: seen.append(u.exc_type.__name__)
    try:
        gi = g()
        assert next(gi) == 1
        try:
            gi.throw(AttributeError)
            print("broken_throw: NO_ERROR")
        except BaseException as e:
            print("broken_throw:", type(e).__name__)
        del gi

        seen.clear()
        gi2 = g()
        assert next(gi2) == 1
        gi2.close()
    finally:
        sys.unraisablehook = orig
    print("broken_close_unraisable:", seen)


test_broken_getattr()


# 4. anext(agen, default) after close() and on throw() -> StopAsyncIteration
def test_anext_iter():
    class MyError(Exception):
        pass

    @types.coroutine
    def _async_yield(v):
        yield v
        return (yield v + 1)

    async def agen_close():
        await _async_yield(1)
        yield "x"

    a = agen_close()
    with contextlib.closing(anext(a, "default").__await__()) as g:
        v1 = g.send(None)
        g.close()
        try:
            g.send(None)
            err = "NO_ERROR"
        except RuntimeError as e:
            err = "cannot reuse" in str(e)
    print("anext_after_close:", v1, err)

    async def agen_catch_return():
        try:
            await _async_yield(10)
        except MyError:
            return
        yield "aaa"

    a2 = agen_catch_return()
    with contextlib.closing(anext(a2, "default").__await__()) as g2:
        v2 = g2.send(None)
        try:
            g2.throw(MyError())
            v3 = "NO_ERROR"
        except StopIteration as e:
            v3 = e.value
    print("anext_throw_default:", v2, v3)


test_anext_iter()


# 5. Generator inherits modified func.__name__ and func.__qualname__
def test_gen_func_names():
    def func():
        yield 1

    func.__name__ = "custom_name"
    func.__qualname__ = "custom_qualname"
    g = func()
    ge = (x for x in range(1))
    print("gen_names:", g.__name__, g.__qualname__, ge.__qualname__)


test_gen_func_names()


# 6. gen.throw(BadExc) where BadExc.__new__ returns non-BaseException
def test_throw_bad_exc():
    class E(Exception):
        def __new__(cls, *args, **kwargs):
            return cls

    def boring():
        yield

    g = boring()
    try:
        g.throw(E)
        r1 = "NO_ERROR"
    except TypeError as e:
        r1 = "should have returned an instance of BaseException" in str(e)
    try:
        next(g)
        r2 = "NOT_EXHAUSTED"
    except StopIteration:
        r2 = "EXHAUSTED"

    def catching():
        try:
            yield
        except TypeError as e:
            return "should have returned an instance of BaseException" in str(e)

    g2 = catching()
    next(g2)
    try:
        g2.throw(E)
        r3 = "NO_STOP"
    except StopIteration as e:
        r3 = e.value
    print("throw_bad_exc:", r1, r2, r3)


test_throw_bad_exc()


# 7. list(weakref.proxy(gen)) works without TypeError from sq_length
def test_weakref_proxy_list():
    def gen():
        yield "foo!"

    gi = gen()
    p = weakref.proxy(gi)
    print("weakref_proxy_list:", list(p))


test_weakref_proxy_list()


# 8. readonly generator attribute message & unraisable traceback on ignored GeneratorExit
def test_gen_ro_and_unraisable_tb():
    def gen():
        yield 1

    g = gen()
    try:
        g.gi_running = 42
        print("ro_attr: NO_ERROR")
    except AttributeError as e:
        print("ro_attr:", str(e))

    def bad():
        try:
            yield
        except GeneratorExit:
            yield "ignored"

    seen = []
    orig = sys.unraisablehook
    sys.unraisablehook = lambda u: seen.append((u.exc_type.__name__, u.exc_traceback is not None))
    try:
        b = bad()
        next(b)
        del b
    finally:
        sys.unraisablehook = orig
    print("unraisable_tb:", seen)


test_gen_ro_and_unraisable_tb()


# 9. yield SyntaxError wordings
for label, src in (
    ("yield_assign", "def f(): x = yield = y"),
    ("yield_paren_assign", "def f(): (yield bar) = y"),
    ("yield_augassign", "def f(): (yield bar) += y"),
):
    try:
        compile(src, "<t>", "exec")
        print(label, "NO_ERROR")
    except SyntaxError as e:
        print(label, e.msg)
