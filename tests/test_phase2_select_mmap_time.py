"""Differential tests for select, mmap+re buffer protocol, and time validation."""

import mmap
import os
import re
import select
import sys
import threading
import time


def test_select_fixes():
    class Nope:
        pass

    try:
        select.select([Nope()], [], [])
        assert False
    except TypeError:
        pass
    try:
        select.select([], [], [], "not a number")
        assert False
    except TypeError:
        pass
    try:
        type(select.poll())()
        assert False
    except TypeError:
        pass
    r, w = os.pipe()
    os.close(r)
    try:
        select.select([r], [], [], 0)
        assert False
    except OSError as e:
        assert e.errno == 9
    finally:
        os.close(w)
    assert select.PIPE_BUF == 4096
    print("select ok")


def test_mmap_re():
    with mmap.mmap(-1, 64) as m:
        m[:12] = b"123hello456!"
        hit = re.search(b"[a-z]+", m)
        assert hit is not None
        assert hit.group(0) == b"hello"
    print("mmap_re ok")


def test_time_fixes():
    tt = time.localtime(-1)
    assert time.mktime(tt) == -1.0
    assert time.strftime("%Y %m %d %H %M %S %w %j", (2000, 0, 0, 0, 0, 0, 0, 0, 0)) == "2000 01 01 00 00 00 1 001"
    if sys.version_info >= (3, 12, 4):
        assert time.strftime("\0%Y\0", (2025, 1, 1, 0, 0, 0, 0, 1, 0)) == "\x002025\x00"
    for bad in ((1900, 13, 1, 0, 0, 0, 0, 1, -1), (1900, 1, 32, 0, 0, 0, 0, 1, -1)):
        try:
            time.strftime("", bad)
            assert False
        except ValueError:
            pass
    for bad_y in (2147483648, -2147481749):
        try:
            time.asctime((bad_y, 1, 1, 0, 0, 0, 0, 1, 0))
            assert False
        except OverflowError:
            pass
    for bad_ts in (-1e200, 1e200):
        try:
            time.gmtime(bad_ts)
            assert False
        except OverflowError:
            pass
    cid = time.pthread_getcpuclockid(threading.get_ident())
    assert isinstance(cid, int)
    assert time.clock_gettime(cid) >= 0.0
    assert hasattr(time, "clock_settime") and hasattr(time, "clock_settime_ns")
    print("time ok")


test_select_fixes()
test_mmap_re()
test_time_fixes()
