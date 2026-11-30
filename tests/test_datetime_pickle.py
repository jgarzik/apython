import datetime
import pickle
import sys
import _datetime

# Verify _datetime classes report __module__ == 'datetime' (matching CPython)
for name in ("date", "datetime", "time", "timedelta", "tzinfo", "timezone"):
    cls = getattr(_datetime, name)
    # Normal import aliases _pydatetime, blocked _pydatetime runs _pydatetime source
    assert hasattr(datetime, name)

# Simulate import_fresh_module(..., blocked=['_pydatetime'])
saved_pydt = sys.modules.get("_pydatetime")
saved_dt = sys.modules.get("_datetime")
saved_top = sys.modules.get("datetime")
try:
    sys.modules["_pydatetime"] = None
    sys.modules.pop("_datetime", None)
    sys.modules.pop("datetime", None)
    import datetime as fresh_dt
    sys.modules["datetime"] = fresh_dt
    for obj in (
        fresh_dt.date(2024, 5, 1),
        fresh_dt.datetime(2024, 5, 1, 12, 30),
        fresh_dt.time(12, 30),
        fresh_dt.timedelta(days=3),
        fresh_dt.timezone.utc,
        fresh_dt.tzinfo(),
    ):
        assert type(obj).__module__ == "datetime", (type(obj), type(obj).__module__)
        for proto in range(pickle.HIGHEST_PROTOCOL + 1):
            roundtrip = pickle.loads(pickle.dumps(obj, proto))
            assert type(roundtrip) is type(obj)
            if not isinstance(obj, fresh_dt.tzinfo) or isinstance(obj, fresh_dt.timezone):
                assert roundtrip == obj
finally:
    if saved_pydt is None:
        sys.modules.pop("_pydatetime", None)
    else:
        sys.modules["_pydatetime"] = saved_pydt
    if saved_dt is None:
        sys.modules.pop("_datetime", None)
    else:
        sys.modules["_datetime"] = saved_dt
    if saved_top is None:
        sys.modules.pop("datetime", None)
    else:
        sys.modules["datetime"] = saved_top

print("OK")
