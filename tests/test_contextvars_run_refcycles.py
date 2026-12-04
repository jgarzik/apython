# Context.run() must not retain callable, args, kwargs, or context locals in
# its detached frame snapshot when an exception unwinds through it.  In CPython
# Context.run is C so it has no Python frame on the f_back chain; in apython
# lib/_contextvars.py implements it in Python, so leaving locals bound past
# exit keeps the asyncio Task / Handle / arguments alive through any surviving
# exception traceback and creates refcycles on unretrieved task exceptions.

import asyncio
import contextvars
import gc
import weakref


def test_context_run_does_not_retain_callable_or_args():
    class Marker:
        pass

    class CallableObj:
        def __init__(self, marker):
            self.marker = marker

        def __call__(self):
            raise ValueError("from context.run")

    def boom(obj):
        obj = None
        raise ValueError("from context.run")

    m1 = Marker()
    wr_m1 = weakref.ref(m1)
    cb = CallableObj(m1)
    m2 = Marker()
    wr_m2 = weakref.ref(m2)

    exc1 = exc2 = None
    gc.disable()
    try:
        try:
            contextvars.copy_context().run(cb)
        except ValueError as e:
            exc1 = e
        del cb, m1
        try:
            contextvars.copy_context().run(boom, m2)
        except ValueError as e:
            exc2 = e
        del m2
        # Clear boom/CallableObj.__call__ frames on the traceback? No: boom
        # already dropped obj, and CallableObj.__call__ still holds self, so
        # test boom(m2) where boom cleared its own local!
        alive_arg = wr_m2() is not None
        # Clear exc1's innermost frame (__call__) so only outer frames remain
        t = exc1.__traceback__
        while t.tb_next is not None:
            t = t.tb_next
        t.tb_frame.clear()
        alive_cb = wr_m1() is not None
    finally:
        gc.enable()
    print("context_run_alive_arg", alive_arg)
    print("context_run_alive_cb", alive_cb)
    print("context_run_exc_referrers", len(gc.get_referrers(exc1)), len(gc.get_referrers(exc2)))


async def test_unretrieved_task_exc_no_gc():
    name = contextvars.ContextVar("name", default="foo")
    caught = []

    def handler(loop, ctx):
        caught.append((name.get(), type(ctx["exception"]).__name__))

    async def boom():
        name.set("bar")
        1 / 0

    loop = asyncio.get_running_loop()
    loop.set_exception_handler(handler)
    loop.create_task(boom())
    await asyncio.sleep(0)
    print("unretrieved_task_caught", caught)


async def test_taskgroup_parent_task_refcycle():
    tg = asyncio.TaskGroup()

    class _Done(Exception):
        pass

    async def coro_fn():
        async with tg:
            raise _Done

    gc.disable()
    try:
        exc = None
        try:
            async with asyncio.TaskGroup() as tg2:
                task_wr = weakref.ref(tg2.create_task(coro_fn()))
        except* _Done as excs:
            exc = excs.exceptions[0].exceptions[0]
        task_dead = task_wr() is None
    finally:
        gc.enable()
    print("taskgroup_task_dead", task_dead)
    print("taskgroup_exc_referrers", len(gc.get_referrers(exc)))


test_context_run_does_not_retain_callable_or_args()
asyncio.run(test_unretrieved_task_exc_no_gc())
asyncio.run(test_taskgroup_parent_task_refcycle())
