"""time: seconds, clock ids and time tuples that are out of range or no number."""
import os
import time

os.environ["TZ"] = "UTC"
time.tzset()


def t(n, f, *a):
    try:
        r = f(*a)
        print(n, "a float" if isinstance(r, float) else r)
    except Exception as e:
        print(n, type(e).__name__, e)


class I:
    def __init__(s, v):
        s.v = v

    def __index__(s):
        return s.v


class F:
    def __init__(s, v):
        s.v = v

    def __float__(s):
        return s.v


for f in (time.localtime, time.gmtime, time.ctime):
    for v in (2**2000, -2**2000, 2**63, -2**63, 2**62, 1e300, float("nan"), float("inf"), "a", None, I(5), I(2**70), F(1.5), 2**40, 1j):
        if v is None:           # now
            print(f.__name__, type(f(v)).__name__)
        else:
            t(f.__name__, f, v)
for v in (2**2000, 2**63, 1e300, -1, -1.5, float("nan"), "a", None, I(0), F(0.0), -2**70): t("sleep", time.sleep, v)
for v in ((2**70,)*9, (2**40, 1, 1, 0, 0, 0, 0, 1, 0), (1,)*8, (2000, 2**40, 1, 0, 0, 0, 0, 1, 0), ("a",)*9): t("mk", time.mktime, v); t("sf", time.strftime, "%Y", v); t("as", time.asctime, v)
for v in (time.clock_getres, time.clock_gettime):
    for a in ((2**70,), ("a",), (2**40,)): t(v.__name__, v, *a)
for v in (-1, -2**31, 2**31, 99): t("cg", time.clock_gettime, v); t("cr", time.clock_getres, v); t("cgn", time.clock_gettime_ns, v)
for v in (2**31, -2**31-1, 2**70, "a"): t("sp", lambda: os.sched_setparam(0, os.sched_param(v)))
for v in ((2000, 13, "a", 0, 0, 0, 0, 1, 0), (-2**31, 1, 1, 0, 0, 0, 0, 1, 0), (2000, 13, 40, 0, 0, 0, 0, 1, 0), (-2**40,)*9): t("sf", time.strftime, "%Y", v); t("mk", time.mktime, v)
