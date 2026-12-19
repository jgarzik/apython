# Names and answers that CPython's modules have.
import array
import socket
import sys
import unicodedata
import zlib

print(hasattr(socket, "AF_LOCAL"), socket.AddressFamily(1), repr(socket.AddressFamily(1)))
print(socket.AF_DECnet, zlib.__version__)

old = unicodedata.ucd_3_2_0
print(old.name("a"), old.name("\xe9"), old.name("\uac00"), old.name("\u0221", None))
for args in (("\u0221",), ("\x00",), ("\U0001f600",), ("ab",), (), (5,)):
    try:
        print(old.name(*args))
    except (TypeError, ValueError) as e:
        print(type(e).__name__, e if type(e) is ValueError else "")
print(old.name("\U0001f600", "none"), old.name("\x00", 1.5))

print(sys.is_stack_trampoline_active(), sys.deactivate_stack_trampoline())
for args in (("no such backend",), (), (5,), ("a", "b")):
    try:
        sys.activate_stack_trampoline(*args)
    except (TypeError, ValueError) as e:
        print(type(e).__name__)
print(callable(sys._debugmallocstats))

# The buffer counts: one item's size more per item it has room for.
for code in "bhiqfd":
    a = array.array(code, [1] * 100)
    empty = array.array(code)
    print(code, sys.getsizeof(a) - sys.getsizeof(empty) >= 100 * a.itemsize,
          a.__sizeof__() - empty.__sizeof__() == sys.getsizeof(a) - sys.getsizeof(empty))
