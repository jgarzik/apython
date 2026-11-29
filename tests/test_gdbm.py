# _gdbm, dbm.gnu, and minimal _locale (setlocale / localeconv).
#
# Tests the native _gdbm module over libgdbm and _locale over libc, diffed
# against CPython 3.12.
import _gdbm
import dbm
import dbm.gnu as gdbm
import locale
import os
import tempfile
import threading


class FakePath:
    def __init__(self, path):
        self.path = path

    def __fspath__(self):
        return self.path


# --- module surface ---
print("error is OSError:", issubclass(_gdbm.error, OSError))
print("error module:", _gdbm.error.__module__)
print("open_flags:", _gdbm.open_flags)
print("version tuple:", isinstance(_gdbm._GDBM_VERSION, tuple),
      len(_gdbm._GDBM_VERSION) == 3,
      all(isinstance(x, int) for x in _gdbm._GDBM_VERSION))

with tempfile.TemporaryDirectory() as d:
    fn = os.path.join(d, "test.gdbm")

    # --- disallow instantiation ---
    g = gdbm.open(fn, "c")
    try:
        type(g)()
        print("disallow: FAIL")
    except TypeError:
        print("disallow: TypeError")
    g.close()

    # --- basic CRUD, bytes/str/unicode/buffer/NUL/empty values ---
    with gdbm.open(fn, "n") as g:
        print("empty bool/len:", bool(g), len(g), g.keys(), g.firstkey())
        g["a"] = "b"
        g[b"bytes \xbd"] = b"val \xbd"
        g["uni \U0001f40d"] = "val \U0001f40d"
        g[b"nul\x00key"] = b"nul\x00val"
        g[b"empty"] = b""

        # Reject mutable/non-bytes buffers (matches CPython s#)
        for bad_buf in (bytearray(b"ba"), memoryview(b"mv")):
            try:
                g[bad_buf] = b"v"
                print("bad buf key: FAIL")
            except TypeError:
                pass
            try:
                g[b"a"] = bad_buf
                print("bad buf val: FAIL")
            except TypeError:
                pass

        print("nonempty bool/len:", bool(g), len(g), g.__bool__(), g.__len__())
        print("sorted keys:", sorted(g.keys()))
        print("in checks:", "a" in g, b"a" in g, "uni \U0001f40d" in g,
              b"missing" in g, b"empty" in g, g.__contains__(b"a"))
        print("values:", g["a"], g.__getitem__(b"bytes \xbd"), g["uni \U0001f40d"],
              g[b"nul\x00key"], g[b"empty"])

        # firstkey / nextkey traversal
        seen = []
        k = g.firstkey()
        while k is not None:
            seen.append(k)
            k = g.nextkey(k)
        print("traversal matches keys:", sorted(seen) == sorted(g.keys()))

        # get & setdefault
        print("get present:", g.get("a"), g.get(b"empty"))
        print("get missing:", g.get("nope"), g.get("nope", b"def"))
        print("setdefault existing:", g.setdefault(b"empty"), g.setdefault("a", "x"))
        print("setdefault new:", g.setdefault("newk", "newv"), g[b"newk"])
        try:
            g.setdefault("bad_none")
            print("setdefault none: FAIL")
        except TypeError:
            print("setdefault none: TypeError")

        # delete & missing KeyError
        del g["newk"]
        print("after del len:", len(g), "newk" in g)
        try:
            del g["newk"]
            print("del missing: FAIL")
        except KeyError:
            print("del missing: KeyError")
        try:
            _ = g["newk"]
            print("get missing sub: FAIL")
        except KeyError:
            print("get missing sub: KeyError")

        g.sync()

    # --- closed DB errors ---
    for op in (lambda: g["a"], lambda: g.keys(), lambda: len(g),
               lambda: bool(g), lambda: "a" in g, lambda: g.firstkey(),
               lambda: g.sync(), lambda: g.reorganize()):
        try:
            op()
            print("closed: FAIL")
        except gdbm.error as e:
            assert str(e) == "GDBM object has already been closed", repr(str(e))
    print("closed errors: ok")

    # --- flags: r/w/c/n + f/s/u, and invalid flags ---
    for m in ("c", "r", "w", "n"):
        with gdbm.open(fn, m):
            pass
        for extra in ("f", "s", "u"):
            with gdbm.open(fn, m + extra):
                pass
    print("all flags: ok")

    for bad in ("", "x", "rx", "cz"):
        try:
            gdbm.open(fn, bad)
            print("bad flag FAIL:", bad)
        except gdbm.error:
            pass
    print("bad flags: ok")

    # --- reorganize shrinks after large deletion ---
    reorg_fn = os.path.join(d, "reorg.gdbm")
    with gdbm.open(reorg_fn, "n") as g:
        s0 = os.path.getsize(reorg_fn)
        g["big"] = "x" * max(s0, 16384)
        s1 = os.path.getsize(reorg_fn)
        del g["big"]
        s_del = os.path.getsize(reorg_fn)
        g.reorganize()
        s2 = os.path.getsize(reorg_fn)
    print("reorganize:", s1 > s0, s_del == s1, s2 < s1, s2 >= s0)

    # --- read-only database refuses writes & deletes with gdbm.error ---
    with gdbm.open(fn, "c") as g:
        g[b"k"] = b"v"
    with gdbm.open(fn, "r") as g:
        for fn_op in (
            lambda: g.__setitem__(b"k", b"v2"),
            lambda: g.__delitem__(b"k"),
            lambda: g.__delitem__(b"nope"),
        ):
            try:
                fn_op()
                print("ro: FAIL")
            except gdbm.error:
                pass
    print("readonly errors: ok")

    # --- bytes / PathLike / nonexisting .filename / embedded NUL ---
    for p in (os.fsencode(fn), FakePath(fn), FakePath(os.fsencode(fn))):
        with gdbm.open(p, "r") as g:
            assert g[b"k"] == b"v"
    print("path types: ok")

    missing = os.path.join(d, "does-not-exist.gdbm")
    try:
        gdbm.open(missing, "r")
        print("nonexisting: FAIL")
    except gdbm.error as e:
        print("nonexisting filename match:", e.filename == missing,
              missing in str(e))

    try:
        gdbm.open(fn + "\x00bad", "c")
        print("nul path: FAIL")
    except ValueError:
        print("nul path: ValueError")

    # --- type checks on contains & assign ---
    with gdbm.open(fn, "c") as g:
        for bad_k in (123, None, [b"a"]):
            try:
                _ = bad_k in g
                print("contains bad: FAIL")
            except TypeError:
                pass
            try:
                g[bad_k] = b"x"
                print("set bad key: FAIL")
            except TypeError:
                pass
        try:
            g[b"k"] = 123
            print("set bad val: FAIL")
        except TypeError:
            pass
    print("type checks: ok")

    # --- whichdb identifies dbm.gnu ---
    print("whichdb gnu:", dbm.whichdb(fn))

    # --- multithreaded reads/writes on shared handle ---
    mt_fn = os.path.join(d, "mt.gdbm")
    with gdbm.open(mt_fn, "n") as g:
        errs = []

        def worker(tid):
            try:
                for i in range(40):
                    k = f"t{tid}_{i}".encode()
                    v = f"v{tid}_{i}".encode()
                    g[k] = v
                    assert g[k] == v
                    assert k in g
            except Exception as exc:
                errs.append(exc)

        threads = [threading.Thread(target=worker, args=(t,)) for t in range(4)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        print("threaded gdbm:", len(errs), len(g))

# --- minimal _locale sanity ---
orig = locale.setlocale(locale.LC_ALL)
c_loc = locale.setlocale(locale.LC_ALL, "C")
conv = locale.localeconv()
print("locale C:", c_loc, conv["decimal_point"], conv["grouping"],
      conv["frac_digits"] == locale.CHAR_MAX)
try:
    locale.setlocale(locale.LC_ALL, "no_SUCH_LOCALE_zzz")
    print("bad locale: FAIL")
except locale.Error:
    print("bad locale: locale.Error")
locale.setlocale(locale.LC_ALL, orig)
