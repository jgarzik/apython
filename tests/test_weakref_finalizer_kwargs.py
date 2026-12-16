# Weakref callbacks, __del__ finalizers, and sys.unraisablehook triggered by GC
# or deallocation while an outer keyword-argument call is in flight must not
# inherit or clobber ThreadState.kw_names_pending.
import gc
import sys
import weakref


class Target:
    pass


class Box:
    def __init__(self, a=0, b=0):
        self.a = a
        self.b = b


seen_wr = []
seen_del = []
seen_hook = []


def wr_cb(ref, selfref=None):
    # Matches WeakKeyDictionary.remove(k, selfref=...) arity: 1 positional arg,
    # 2 parameters. Inheriting a 2-element kw_names_pending caused func_call to
    # underflow positional_count and read past the 1-arg stack buffer.
    seen_wr.append((ref() is None, selfref))


def wr_cb_raise(ref, selfref=None):
    raise RuntimeError("cb boom")


class Finalizable:
    def __del__(self):
        seen_del.append(True)


old_hook = sys.unraisablehook
sys.unraisablehook = lambda args: seen_hook.append(args.exc_type.__name__)

old_thresh = gc.get_threshold()
refs = []
gc.set_threshold(1, 1, 1)
try:
    for i in range(40):
        t = Target()
        t.cycle = t
        refs.append(weakref.ref(t, wr_cb))
        del t

        t2 = Target()
        t2.cycle = t2
        refs.append(weakref.ref(t2, wr_cb_raise))
        del t2

        f = Finalizable()
        f.cycle = f
        del f

        b = Box(a=i, b=i + 1)
        assert b.a == i and b.b == i + 1
finally:
    gc.set_threshold(*old_thresh)
    gc.collect()
    sys.unraisablehook = old_hook

print("wr:", len(seen_wr) == 40, all(x == (True, None) for x in seen_wr))
print("del:", len(seen_del) == 40)
print("hook:", len(seen_hook) == 40, set(seen_hook))
