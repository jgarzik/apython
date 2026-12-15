"""Parity tests for native libc syslog(3) module."""

import sys
import syslog


def _check_raises(exc_type, fn, *args, **kwargs):
    try:
        fn(*args, **kwargs)
    except exc_type:
        return True
    except BaseException as e:
        raise AssertionError(
            f"expected {exc_type.__name__}, got {type(e).__name__}: {e}"
        )
    raise AssertionError(f"expected {exc_type.__name__}, did not raise")


def test_syslog_surface():
    for leaked in ("os", "time", "_PATH", "_sock", "_open", "_ident"):
        assert leaked not in dir(syslog), leaked
    for name in (
        "openlog", "syslog", "closelog", "setlogmask", "LOG_MASK", "LOG_UPTO",
        "LOG_EMERG", "LOG_ALERT", "LOG_CRIT", "LOG_ERR", "LOG_WARNING",
        "LOG_NOTICE", "LOG_INFO", "LOG_DEBUG",
        "LOG_PID", "LOG_CONS", "LOG_ODELAY", "LOG_NDELAY", "LOG_NOWAIT", "LOG_PERROR",
        "LOG_KERN", "LOG_USER", "LOG_MAIL", "LOG_DAEMON", "LOG_AUTH",
        "LOG_SYSLOG", "LOG_LPR", "LOG_NEWS", "LOG_UUCP", "LOG_CRON",
        "LOG_AUTHPRIV", "LOG_LOCAL0", "LOG_LOCAL7",
    ):
        assert hasattr(syslog, name), name


def test_syslog_errors():
    _check_raises(TypeError, syslog.openlog, None)
    _check_raises(TypeError, syslog.openlog, 123)
    _check_raises(TypeError, syslog.openlog, bad=1)
    _check_raises(UnicodeEncodeError, syslog.openlog, "\ud800")

    _check_raises(TypeError, syslog.syslog)
    _check_raises(TypeError, syslog.syslog, 1, "a", "b")
    _check_raises(TypeError, syslog.syslog, message="hi")
    _check_raises(TypeError, syslog.syslog, syslog.LOG_INFO, 5)
    _check_raises(UnicodeEncodeError, syslog.syslog, "\ud800")
    _check_raises(ValueError, syslog.syslog, "a\x00b")

    _check_raises(TypeError, syslog.setlogmask, maskpri=0)
    _check_raises(TypeError, syslog.LOG_MASK, "x")
    _check_raises(TypeError, syslog.LOG_UPTO, "x")
    _check_raises(TypeError, syslog.closelog, 1)


def test_syslog_operations_and_audit():
    events = []
    sys.addaudithook(lambda e, a: events.append((e, a)) if e.startswith("syslog.") else None)

    old = syslog.setlogmask(syslog.LOG_UPTO(syslog.LOG_WARNING))
    try:
        assert syslog.setlogmask(0) == syslog.LOG_UPTO(syslog.LOG_WARNING)
    finally:
        syslog.setlogmask(old)

    syslog.openlog("apython-test", syslog.LOG_PID, syslog.LOG_LOCAL0)
    syslog.openlog(ident="kw-test", logoption=syslog.LOG_ODELAY, facility=syslog.LOG_DAEMON)
    syslog.syslog(syslog.LOG_INFO, "hello")
    syslog.syslog("hello2")
    syslog.closelog()
    syslog.closelog()  # idempotent

    assert ("syslog.openlog", ("apython-test", syslog.LOG_PID, syslog.LOG_LOCAL0)) in events
    assert ("syslog.openlog", ("kw-test", syslog.LOG_ODELAY, syslog.LOG_DAEMON)) in events
    assert ("syslog.syslog", (syslog.LOG_INFO, "hello")) in events
    assert ("syslog.syslog", (syslog.LOG_INFO, "hello2")) in events
    assert ("syslog.closelog", ()) in events


test_syslog_surface()
test_syslog_errors()
test_syslog_operations_and_audit()
print("OK")
