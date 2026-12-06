# sys.getsizeof must treat __sizeof__'s result the way CPython's
# _PySys_GetSizeOf does: an int (or int subclass) only, converted as a
# Py_ssize_t, released, refused when negative, plus the GC header when the
# object is tracked.
#
# It used to hand back whatever __sizeof__ returned for an untracked object,
# add 16 to the raw bits of a non-int for a tracked one, and never release
# the result it converted -- an int subclass instance returned by __sizeof__
# was never freed.
import sys
import gc


class I(int):
    def __del__(self):
        print("I freed", int(self))


class Tracked:                      # instances are GC-tracked
    def __sizeof__(self):
        return I(40)


n = sys.getsizeof(Tracked())
print(n > 40)
gc.collect()
print("after collect")


class Plain:
    __slots__ = ()                  # no __dict__, still has __sizeof__ below

    def __sizeof__(self):
        return 24


print(sys.getsizeof(Plain()) >= 24)


def show(cls, *default):
    try:
        print(cls.__name__, sys.getsizeof(cls(), *default))
    except (TypeError, ValueError, OverflowError) as e:
        print(cls.__name__, type(e).__name__, e)


class Str:
    def __sizeof__(self):
        return "abc"


class Neg:
    def __sizeof__(self):
        return -1


class Flt:
    def __sizeof__(self):
        return 2.5


class Huge:
    def __sizeof__(self):
        return 2 ** 70


class Idx:
    def __index__(self):
        return 8


class ViaIndex:
    def __sizeof__(self):
        return Idx()


for c in (Str, Neg, Flt, Huge, ViaIndex):
    show(c)
# A TypeError from the conversion yields the default; a ValueError does not.
show(Str, "dflt")
show(Flt, "dflt")
show(Neg, "dflt")
