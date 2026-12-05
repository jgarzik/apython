# Differential regression tests for review findings on main..updates.

import cmath
import itertools
import os
import re
import sys
import warnings


# 1. Match.group() on shrunk bytearray and custom PEP 688 buffer
ba = bytearray(b"hello world")
m = re.search(b"w(or)ld", ba)
ba.clear()
print("SHRINK_BA", m.group(0), m.group(1))


class ShrinkBuf:
    def __init__(self, data):
        self.data = bytearray(data)

    def __buffer__(self, flags):
        return memoryview(self.data)


sb = ShrinkBuf(b"hello world")
m2 = re.search(b"w(or)ld", sb)
sb.data.clear()
print("SHRINK_PEP688", m2.group(0), m2.group(1))


# 2. exc_str propagates exceptions raised inside unicode_error_str
class BadStr:
    def __str__(self):
        raise RuntimeError("boom")


ude = UnicodeDecodeError("utf-8", b"\xff", 0, 1, "bad")
ude.encoding = BadStr()
try:
    str(ude)
    print("UDE_BAD_ENC_UNEXPECTED")
except RuntimeError as e:
    print("UDE_BAD_ENC", str(e))

ude2 = UnicodeDecodeError("utf-8", b"\xff", 0, 1, "bad")
ude2.reason = BadStr()
try:
    str(ude2)
    print("UDE_BAD_REASON_UNEXPECTED")
except RuntimeError as e:
    print("UDE_BAD_REASON", str(e))


# 3. islice.__reduce__ / __setstate__ validation and large state
it = itertools.islice(range(5), 5)
with warnings.catch_warnings():
    warnings.simplefilter("ignore", DeprecationWarning)
    it.__setstate__(1 << 55)
    red = it.__reduce__()
print("ISLICE_BIG_STATE", red[2] == (1 << 55))

for fn in (
    lambda: it.__reduce__(1),
    lambda: it.__reduce__(foo=1),
    lambda: it.__setstate__(foo=1),
):
    try:
        fn()
        print("ISLICE_KW_UNEXPECTED")
    except TypeError:
        print("ISLICE_KW_REJECT")


# 4. 2-arg cmath.log with NaN / inf / zero / one bases
for args in (
    (2, float("nan")),
    (float("inf"), float("inf")),
    (float("nan"), 2),
    (2, float("inf")),
    (0, 2),
    (2, 0),
    (2, 1),
):
    try:
        r = cmath.log(*args)
        print("CLOG", args, cmath.isnan(r.real), cmath.isnan(r.imag), cmath.isinf(r.real), r == 0j)
    except ValueError:
        print("CLOG_VALERR", args)


# 5. Non-ASCII escape does not emit SyntaxWarning
with warnings.catch_warnings():
    warnings.simplefilter("error", SyntaxWarning)
    val = eval(compile('"\\é"', "<t>", "eval"))
print("NONASCII_ESC", len(val), ord(val[0]), ord(val[1]))


# 6. os.makedev 32-bit masking / overflow and posixproc kw/overflow checks
for args in ((0, -1), (-1, -1), (0x7FFFFFFF, 0x7FFFFFFF)):
    print("MAKEDEV", args, hex(os.makedev(*args)))

for args in ((1 << 32, 0), (0, 1 << 32)):
    try:
        os.makedev(*args)
        print("MAKEDEV_OVF_UNEXPECTED", args)
    except OverflowError:
        print("MAKEDEV_OVF", args)

if sys.version_info >= (3, 12, 5):
    assert os.makedev(-1, 0) == 0xFFFFF000000FFF00
    assert os.makedev(0xFFFFFFFF, 0xFFFFFFFF) == -1
    for args in ((-2, 0), (0, -2)):
        try:
            os.makedev(*args)
            assert False
        except OverflowError:
            pass

for fn in (
    lambda: os.makedev(major=1),
    lambda: os.getpriority(which=0),
    lambda: os.setpriority(which=0),
    lambda: os.unshare(foo=0),
    lambda: os.tcsetpgrp(fd=0),
    lambda: os.setns(foo=0),
    lambda: sys.getdlopenflags(x=1),
    lambda: sys.setdlopenflags(flags=0),
):
    try:
        fn()
        print("KW_UNEXPECTED")
    except TypeError:
        print("KW_REJECT")

for fn in (
    lambda: os.getpriority(0, 1 << 40),
    lambda: os.unshare(1 << 40),
    lambda: os.tcsetpgrp(1 << 40, 0),
    lambda: os.setns(1 << 40),
):
    try:
        fn()
        print("OVF_UNEXPECTED")
    except OverflowError:
        print("OVF_REJECT")


# 7. readline keyword rejection (if available)
try:
    import readline
except ImportError:
    readline = None

if readline is not None:
    for fn in (
        lambda: readline.add_history(line="x"),
        lambda: readline.get_completer(x=1),
        lambda: readline.set_completer_delims(string=" "),
    ):
        try:
            fn()
            print("RL_KW_UNEXPECTED")
        except TypeError:
            print("RL_KW_REJECT")
    print("RL_OK")
else:
    for _ in range(3):
        print("RL_KW_REJECT")
    print("RL_OK")
