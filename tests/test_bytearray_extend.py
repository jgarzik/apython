"""Differential tests for bytearray.extend() and slice assignment validation."""

from array import array


class IntSub(int):
    pass


class OnlyIndex:
    def __index__(self):
        return 3


class IndexAndIter:
    def __index__(self):
        return 99

    def __iter__(self):
        return iter([65, 66, 67])


class StrSub(str):
    pass


# 1. extend() must reject ints (small & heap), bool, int subclasses, and __index__-only objects
for label, bad in [
    ("smallint", 5),
    ("zero", 0),
    ("neg", -1),
    ("bigint", 2 ** 70),
    ("bool_true", True),
    ("bool_false", False),
    ("int_sub", IntSub(3)),
    ("only_index", OnlyIndex()),
    ("float", 1.5),
    ("none", None),
    ("str", "abc"),
    ("str_sub", StrSub("ab")),
]:
    ba = bytearray(b"x")
    try:
        ba.extend(bad)
        print("extend", label, "ACCEPTED", ba)
    except Exception as e:
        print("extend", label, type(e).__name__, ba)

# 2. extend() must iterate objects with both __index__ and __iter__ (never use __index__ as count)
ba = bytearray(b"!")
ba.extend(IndexAndIter())
print("extend index+iter:", ba)

# 3. extend() still accepts bytes, bytearray, memoryview, buffer exporters, and iterables of ints
ba = bytearray()
ba.extend(b"a")
ba.extend(bytearray(b"b"))
ba.extend(memoryview(b"c"))
ba.extend(array("B", [100, 101]))
ba.extend((102, 103))
ba.extend(iter([104]))
print("extend valid:", ba)

# 4. Slice assignment must likewise reject ints, bool, bigint, int subclasses, and __index__
for label, bad in [
    ("smallint", 3),
    ("bigint", 2 ** 70),
    ("bool_true", True),
    ("bool_false", False),
    ("int_sub", IntSub(2)),
    ("only_index", OnlyIndex()),
    ("index_and_iter", IndexAndIter()),
    ("str", "xy"),
]:
    ba = bytearray(b"abcd")
    try:
        ba[1:3] = bad
        print("slice", label, "ACCEPTED", ba)
    except Exception as e:
        print("slice", label, type(e).__name__, ba)


class OnlyIter:
    def __iter__(self):
        return iter([65, 66, 67])


ba = bytearray(b"abcd")
ba[1:3] = OnlyIter()
print("slice iter:", ba)
