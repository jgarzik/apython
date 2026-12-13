# time.localtime / gmtime / ctime must raise OSError (not OverflowError or
# SystemError) when libc rejects a 64-bit time_t whose year overflows struct tm.

import errno
import time

for fn in (time.localtime, time.gmtime, time.ctime):
    try:
        fn(2**60)
    except OSError as exc:
        assert exc.errno == errno.EOVERFLOW, (fn.__name__, exc)
    else:
        raise AssertionError(f"{fn.__name__}(2**60) did not raise OSError")

    try:
        fn(2**63)
    except OverflowError:
        pass
    else:
        raise AssertionError(f"{fn.__name__}(2**63) did not raise OverflowError")

    try:
        fn(float("nan"))
    except ValueError:
        pass
    else:
        raise AssertionError(f"{fn.__name__}(nan) did not raise ValueError")

print("OK")
