# Coroutine conformance gaps:
# 1. Clearing an unawaited coroutine's cr_frame emits RuntimeWarning once.
# 2. Coroutine.throw() through an await chain keeps delegating frames on the
#    visible call stack (same stack depth as send()).
# 3. Coroutine origin tracking (sys.set_coroutine_origin_tracking_depth,
#    coro.cr_origin, and warnings._warn_unawaited_coroutine including broken
#    or deleted hook fallback).
import contextlib
import gc
import inspect
import sys
import traceback
import types
import warnings


# --- 1. cr_frame.clear() on unawaited coroutine warns once
async def unawaited_f():
    pass


gen = unawaited_f()
with warnings.catch_warnings(record=True) as w:
    warnings.simplefilter("always")
    gen.cr_frame.clear()
print("clear warn:", len(w), [x.category.__name__ for x in w],
      "was never awaited" in str(w[0].message) if w else False)
with warnings.catch_warnings(record=True) as w2:
    warnings.simplefilter("always")
    gen.close()
    del gen
    gc.collect()
print("after clear close/gc:", len(w2))


# --- 2. Stack depth during coroutine.throw() matches coroutine.send()
async def chain_a():
    return await chain_b()


async def chain_b():
    return await chain_c()


@types.coroutine
def chain_c():
    try:
        yield len(traceback.extract_stack())
    except ZeroDivisionError:
        yield len(traceback.extract_stack())


coro = chain_a()
len_send = coro.send(None)
len_throw = coro.throw(ZeroDivisionError)
print("throw stack equal:", len_send == len_throw)


# --- 3. Origin tracking: cr_origin and formatted unawaited warning
def here():
    info = inspect.getframeinfo(inspect.currentframe().f_back)
    return (info.filename, info.lineno)


orig_depth = sys.get_coroutine_origin_tracking_depth()
try:
    async def corofn():
        pass

    sys.set_coroutine_origin_tracking_depth(0)
    with contextlib.closing(corofn()) as c:
        print("depth 0:", c.cr_origin)

    sys.set_coroutine_origin_tracking_depth(1)
    fname, lineno = here()
    with contextlib.closing(corofn()) as c:
        print("depth 1 match:", c.cr_origin == ((fname, lineno + 1, "<module>"),))

    sys.set_coroutine_origin_tracking_depth(2)

    def nested():
        return (here(), corofn())

    fname, lineno = here()
    ((n_fname, n_lineno), c) = nested()
    with contextlib.closing(c):
        print("depth 2 match:",
              c.cr_origin == ((n_fname, n_lineno, "nested"),
                              (fname, lineno + 1, "<module>")))

    sys.set_coroutine_origin_tracking_depth(1000)
    with contextlib.closing(corofn()) as c:
        print("depth 1000 bounded:", 0 < len(c.cr_origin) < 1000)

    # Warning formatting via warnings._warn_unawaited_coroutine
    def a1():
        return corofn()  # origin line a1

    def a2():
        return a1()  # origin line a2

    for d in (0, 1, 2):
        sys.set_coroutine_origin_tracking_depth(d)
        with warnings.catch_warnings(record=True) as w:
            warnings.simplefilter("always")
            a2()
            gc.collect()
        msg = str(w[0].message) if w else ""
        print(f"warn depth {d}:",
              "was never awaited" in msg,
              "Coroutine created at" in msg,
              "origin line a1" in msg,
              "origin line a2" in msg)

    # Broken and missing warnings._warn_unawaited_coroutine fallback
    orig_wuc = warnings._warn_unawaited_coroutine
    orig_unraisable = sys.unraisablehook
    seen_unraisable = []

    def capture_unraisable(args):
        seen_unraisable.append((args.exc_type.__name__, repr(args.object)))

    try:
        sys.unraisablehook = capture_unraisable
        warnings._warn_unawaited_coroutine = lambda c: 1 / 0
        with warnings.catch_warnings(record=True) as w:
            warnings.simplefilter("always")
            c = corofn()
            c_repr = repr(c)
            del c
            gc.collect()
        print("broken hook:",
              len(w),
              "was never awaited" in str(w[0].message) if w else False,
              len(seen_unraisable) == 1 and seen_unraisable[0] == ("ZeroDivisionError", c_repr))

        seen_unraisable.clear()
        del warnings._warn_unawaited_coroutine
        with warnings.catch_warnings(record=True) as w:
            warnings.simplefilter("always")
            corofn()
            gc.collect()
        print("deleted hook:",
              len(w),
              "was never awaited" in str(w[0].message) if w else False,
              len(seen_unraisable))
    finally:
        sys.unraisablehook = orig_unraisable
        warnings._warn_unawaited_coroutine = orig_wuc
finally:
    sys.set_coroutine_origin_tracking_depth(orig_depth)

# frame.clear() when warning hook drops the last reference to the coroutine
async def _unawaited_drop():
    pass

_drop_holder = [_unawaited_drop()]
_drop_calls = 0
_orig_showwarning = warnings.showwarning

def _drop_showwarning(message, category, filename, lineno, file=None, line=None):
    global _drop_calls
    _drop_calls += 1
    _drop_holder.clear()

warnings.showwarning = _drop_showwarning
try:
    with warnings.catch_warnings():
        warnings.simplefilter("always", RuntimeWarning)
        _drop_holder[0].cr_frame.clear()
finally:
    warnings.showwarning = _orig_showwarning
gc.collect()
print("frame_clear_drop_ok:", _drop_calls >= 1)

print("done")
