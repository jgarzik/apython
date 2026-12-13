# ctypes.Structure.__setstate__ must raise TypeError on a non-dict __dict__
# (gh-75498 / issue 31311), and zlib decompress/flush must reject sizes
# exceeding sys.maxsize with OverflowError.

import ctypes
import sys
import zlib


class BadStruct(ctypes.Structure):
    @property
    def __dict__(self):
        return None


try:
    BadStruct().__setstate__({}, b"foo")
except TypeError:
    pass
else:
    raise AssertionError("expected TypeError for non-dict __dict__")


class WorseStruct(ctypes.Structure):
    @property
    def __dict__(self):
        1 / 0


try:
    WorseStruct().__setstate__({}, b"foo")
except ZeroDivisionError:
    pass
else:
    raise AssertionError("expected ZeroDivisionError from __dict__ property")

for call in (
    lambda: zlib.decompress(b"", 15, sys.maxsize + 1),
    lambda: zlib.decompressobj().decompress(b"", sys.maxsize + 1),
    lambda: zlib.decompressobj().flush(sys.maxsize + 1),
):
    try:
        call()
    except OverflowError as exc:
        assert "int too large" in str(exc), str(exc)
    else:
        raise AssertionError("expected OverflowError for sys.maxsize + 1")

print("OK")
