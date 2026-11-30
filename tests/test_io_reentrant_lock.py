"""Verify buffered I/O locking never self-deadlocks on signal re-entry."""

import io
import os
import signal


def test_reentrant_signals():
    r, w = os.pipe()
    wio = io.open(w, "wb")
    reentrant_hits = 0
    zdiv_hits = 0

    def on_alarm(signum, frame):
        wio.write(b"xy")
        1 / 0

    old = signal.signal(signal.SIGALRM, on_alarm)
    try:
        # Fire rapid 1ms SIGALRM interrupts across many lock enter/exit cycles
        # to hit any window between lock acquisition/release and owner tracking.
        for _ in range(30):
            signal.setitimer(signal.ITIMER_REAL, 0.001)
            try:
                while True:
                    for _ in range(50):
                        wio.write(b"xy")
                        wio.flush()
                    os.read(r, 100)
            except RuntimeError as exc:
                assert str(exc).startswith("reentrant call"), repr(str(exc))
                reentrant_hits += 1
            except ZeroDivisionError:
                zdiv_hits += 1
            finally:
                signal.setitimer(signal.ITIMER_REAL, 0)
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, old)
        wio.close()
        os.close(r)

    assert reentrant_hits + zdiv_hits == 30
    print("reentrant_ok:", reentrant_hits + zdiv_hits)


test_reentrant_signals()
