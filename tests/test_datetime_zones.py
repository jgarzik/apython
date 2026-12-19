"""Datetime arithmetic over many values, local time around clock changes, and
what a time zone written in Python is asked."""
import os
import random
import time as _time
from datetime import *

rnd = random.Random(5)
r = rnd.randrange
seen = 0
for i in range(5000):
    d = datetime(r(1, 10000), r(1, 13), r(1, 29), r(24), r(60), r(60), r(10**6))
    t = timedelta(r(-40, 41) if i & 1 else r(-10**6, 10**6),
                  r(-10**5, 10**5), r(-10**6, 10**6))
    try:
        x, y = d + t, d - t
        assert x - d == t and d - y == t and x - t == d
        seen = hash((seen, x.toordinal(), x.hour, x.minute, x.second,
                     x.microsecond, y.toordinal(), y.hour, y.second,
                     x.isocalendar()[:], x.weekday(), x.timetuple()[7]))
        assert datetime.fromisoformat(x.isoformat()) == x
        assert date.fromisocalendar(*x.isocalendar()) == x.date()
        assert date.fromordinal(x.toordinal()) == x.date()
    except OverflowError:
        seen += 1
print(seen)

for zone in ("UTC", "America/New_York", "Australia/Lord_Howe", "Europe/Dublin"):
    os.environ["TZ"] = zone
    _time.tzset()
    print(zone)
    for stamp in (0, 1604210400, 1604212200, 1604214000, 1583650799, 1583650800,
                  1586005199, 1586005200, 1601740800, -1e9, 4102444800.5):
        d = datetime.fromtimestamp(stamp)
        a = d.astimezone()
        print(stamp, d, d.fold, d.timestamp(), a, a.tzname(), a.tzinfo,
              date.fromtimestamp(stamp), d.astimezone(timezone.utc))
    for args in ((2020, 3, 8, 2, 30), (2020, 11, 1, 1, 30), (2020, 4, 5, 1, 45),
                 (2020, 10, 4, 2, 15), (2020, 3, 29, 1, 30)):
        for fold in (0, 1):
            d = datetime(*args, fold=fold)
            print(d, fold, d.timestamp(), d.astimezone())


class Eastern(tzinfo):
    def utcoffset(self, dt):
        return None if dt is None else timedelta(hours=-5) + self.dst(dt)

    def dst(self, dt):
        if dt is None:
            return None
        on = datetime(dt.year, 3, 8, 2)
        off = datetime(dt.year, 11, 1, 1)
        naive = dt.replace(tzinfo=None, fold=0)
        if on <= naive < off:
            return timedelta(hours=1)
        if off <= naive < off + timedelta(hours=1):
            return timedelta(hours=not dt.fold)
        return timedelta(0)

    def tzname(self, dt):
        return "EDT" if self.dst(dt) else "EST"


tz = Eastern()
u = datetime(2020, 3, 8, 5, 30, tzinfo=timezone.utc)
for i in range(4):
    print((u + timedelta(hours=i)).astimezone(tz))
a = datetime(2020, 11, 1, 1, 30, tzinfo=tz)
b = a.replace(fold=1)
print(a, b, a == b, hash(a) == hash(b), b - a, a < b)
print(b == datetime(2020, 11, 1, 6, 30, tzinfo=timezone.utc))
print(a.strftime("%Z %z %:z"), b.timetuple().tm_isdst, b.utctimetuple()[:6])
print(f"{a:%H:%M}", f"{a.date():%d}", f"{a.timetz():%H %Z|%z}", f"{a:}")


class Liar(tzinfo):
    def __init__(self, answer):
        self.answer = answer

    def utcoffset(self, dt):
        return self.answer

    tzname = dst = utcoffset


for answer in (1, "x", timedelta(1), timedelta(-1), timedelta(hours=-24, seconds=1),
               timedelta(microseconds=1), None):
    d = datetime(2020, 1, 1, 12, tzinfo=Liar(answer))
    for f in (d.utcoffset, d.dst, d.tzname, d.isoformat, d.timetuple,
              d.utctimetuple, d.timestamp, lambda: d.astimezone(timezone.utc),
              lambda: hash(d), lambda: d == u, lambda: d - u, lambda: d < u,
              lambda: d.strftime("%z"), lambda: d.strftime("%Z"),
              lambda: d.timetz().isoformat(), lambda: hash(d.timetz())):
        try:
            res = f()
            print(type(res).__name__, "" if isinstance(res, int) else res)
        except Exception as e:
            print(type(e).__name__, e)


class Ratio(float):
    def as_integer_ratio(self):
        return self.give


x = Ratio(1.5)
for x.give in (3, (), (1, 2, 3), (1, 2), (2, 1.5)):
    for op in (timedelta.__mul__, timedelta.__truediv__):
        try:
            print(op(timedelta(days=3), x))
        except Exception as e:
            print(type(e).__name__, e)
