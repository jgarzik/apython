"""Regression tests for Cluster C3 stdlib behavioral gaps."""
import functools
import os
import random
import sqlite3
import string
import sys
import tempfile
import threading
import types
import warnings


# 1. from mod import * invokes PEP 562 module __getattr__ for names in __all__
def test_import_star_module_getattr():
    mod = types.ModuleType("_test_pep562_star_mod")
    mod.__all__ = ["lazy_val", "normal_val"]
    mod.normal_val = 10
    mod.__getattr__ = lambda name: 42 if name == "lazy_val" else (_ for _ in ()).throw(AttributeError(name))
    sys.modules[mod.__name__] = mod
    try:
        ns = {}
        exec(f"from {mod.__name__} import *", ns)
        assert ns["normal_val"] == 10
        assert ns["lazy_val"] == 42
    finally:
        sys.modules.pop(mod.__name__, None)


# 2. random.getrandbits(64) is thread-safe (no duplicate outputs under concurrency)
def test_random_getrandbits_thread_safety():
    rng = random.Random(12345)
    results = []
    lock = threading.Lock()
    barrier = threading.Barrier(4)

    def worker():
        barrier.wait()
        local = [rng.getrandbits(64) for _ in range(5000)]
        with lock:
            results.extend(local)

    threads = [threading.Thread(target=worker) for _ in range(4)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert len(set(results)) == len(results), (
        f"collisions: {len(results) - len(set(results))} out of {len(results)}"
    )


# 3. bytes % formatting calls __bytes__ for %b/%s, and % fetches arg before bad conv check
def test_percent_format_bytes_dunder_and_arg_order():
    class FakeBytes:
        def __bytes__(self):
            return b"123"

    class SubBytes(bytes):
        pass

    assert b"%b" % FakeBytes() == b"123"
    assert b"%s" % FakeBytes() == b"123"
    assert b"%b" % SubBytes(b"xyz") == b"xyz"
    assert b"%r" % "\u0544" == b"'\\u0544'"
    assert b"%a" % "\u0544" == b"'\\u0544'"

    class BadBytes:
        def __bytes__(self):
            return "not bytes"

    try:
        b"%b" % BadBytes()
    except TypeError:
        pass
    else:
        raise AssertionError("Expected TypeError for non-bytes __bytes__")

    try:
        "%s%z" % (1234,)
    except TypeError as e:
        assert "not enough arguments" in str(e), str(e)
    else:
        raise AssertionError("Expected TypeError for '%s%z' % (1234,)")

    try:
        "%(a)z" % {}
    except KeyError:
        pass
    else:
        raise AssertionError("Expected KeyError for '%(a)z' % {}")


# 4. _string.formatter_parser rejects multi-char conversion specifiers
def test_formatter_parser_bad_conversion():
    for bad, expected in [
        ("{asctime!aa}", "expected ':' after conversion specifier"),
        ("{asctime!}", "unmatched '{' in format spec"),
        ("{process", "expected '}' before end of string"),
        ("{", "Single '{' encountered in format string"),
    ]:
        try:
            list(string.Formatter().parse(bad))
        except ValueError as e:
            assert str(e) == expected, (bad, str(e), expected)
        else:
            raise AssertionError(f"Expected ValueError for {bad!r}")


# 5. open(b"path") preserves bytes on f.name
def test_open_bytes_preserves_bytes_name():
    fd, path = tempfile.mkstemp()
    os.close(fd)
    try:
        bpath = os.fsencode(path)
        with open(bpath, "rb") as f:
            assert isinstance(f.name, bytes), f"got {type(f.name)}: {f.name!r}"
            assert f.name == bpath
    finally:
        os.unlink(path)


# 6. sqlite3 default date/timestamp adapter/converter DeprecationWarning points to caller
def test_sqlite3_deprecation_warning_filename():
    expected_file = test_sqlite3_deprecation_warning_filename.__code__.co_filename
    con = sqlite3.connect(":memory:", detect_types=sqlite3.PARSE_DECLTYPES)
    try:
        cur = con.cursor()
        cur.execute("create table t(d date)")
        d = sqlite3.Date(2004, 2, 14)
        with warnings.catch_warnings(record=True) as w:
            warnings.simplefilter("always")
            cur.execute("insert into t(d) values (?)", (d,))
        assert w and os.path.samefile(w[0].filename, expected_file), (
            w[0].filename if w else None, expected_file
        )
        cur.execute("select d from t")
        with warnings.catch_warnings(record=True) as w2:
            warnings.simplefilter("always")
            row = cur.fetchone()
        assert row[0] == d
        assert w2 and os.path.samefile(w2[0].filename, expected_file), (
            w2[0].filename if w2 else None, expected_file
        )
    finally:
        con.close()


# 7. Calling a module with same-named callable suggests mod.mod(...), and lru_cache has METHOD_DESCRIPTOR flag
def test_call_module_suggestion_and_lru_flag():
    mod = types.ModuleType("mod")
    mod.mod = lambda: 1
    try:
        mod()
    except TypeError as e:
        assert str(e) == "'module' object is not callable. Did you mean: 'mod.mod(...)'?", str(e)
    else:
        raise AssertionError("Expected TypeError")

    mod2 = types.ModuleType("mod2")
    mod2.mod2 = 42
    try:
        mod2()
    except TypeError as e:
        assert str(e) == "'module' object is not callable", str(e)
    else:
        raise AssertionError("Expected TypeError")

    # Long ModuleType subclass name must not overflow stack error buffer.
    LongMod = type("M" * 200, (types.ModuleType,), {})
    lm = LongMod("lm")
    lm.lm = lambda: 1
    try:
        lm()
    except TypeError as e:
        assert "object is not callable" in str(e), str(e)
    else:
        raise AssertionError("Expected TypeError")

    Py_TPFLAGS_METHOD_DESCRIPTOR = 1 << 17
    cached = functools.lru_cache(1)(lambda x: x)
    assert type(cached).__flags__ & Py_TPFLAGS_METHOD_DESCRIPTOR


# 8. _curses.window.addch has docstring starting with '[y, x,]'
def test_curses_window_addch_doc():
    import _curses
    doc = _curses.window.addch.__doc__
    assert isinstance(doc, str) and "[y, x,]" in doc.split("\n")[0], repr(doc)


if __name__ == "__main__":
    failed = []
    for name, fn in list(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
                print(f"PASS {name}")
            except Exception as e:
                print(f"FAIL {name}: {type(e).__name__}: {e}")
                failed.append(name)
    if failed:
        sys.exit(1)
    print("ALL PASSED")
