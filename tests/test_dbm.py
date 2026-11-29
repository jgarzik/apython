# _dbm (ndbm), generic dbm.open / dbm.whichdb, and shelve.
#
# Diffed against CPython 3.12 (whose _dbm may be Berkeley DB or GNU gdbm, so
# assertions that depend on Berkeley DB's empty-value quirk avoid printing
# library-specific output).
import _dbm
import dbm
import dbm.ndbm as ndbm
import os
import pickle
import shelve
import sys
import tempfile
import threading


class FakePath:
    def __init__(self, path):
        self.path = path

    def __fspath__(self):
        return self.path


# --- module surface ---
print("error is OSError:", issubclass(_dbm.error, OSError))
print("error module:", _dbm.error.__module__)
print("library is non-empty str:", isinstance(_dbm.library, str) and len(_dbm.library) > 0)

with tempfile.TemporaryDirectory() as d:
    fn = os.path.join(d, "test_ndbm")

    # --- disallow instantiation ---
    db = ndbm.open(fn, "c")
    try:
        type(db)()
        print("disallow: FAIL")
    except TypeError:
        print("disallow: TypeError")
    db.close()

    # --- basic CRUD, bytes/str/unicode/buffer/NUL ---
    with ndbm.open(fn, "n") as db:
        print("empty bool/len:", bool(db), len(db), db.keys())
        db["a"] = "b"
        db[b"bytes \xbd"] = b"val \xbd"
        db["uni \U0001f40d"] = "val \U0001f40d"
        db[b"nul\x00key"] = b"nul\x00val"

        # Reject mutable/non-bytes buffers (matches CPython s#)
        for bad_buf in (bytearray(b"ba"), memoryview(b"mv")):
            try:
                db[bad_buf] = b"v"
                print("bad buf key: FAIL")
            except TypeError:
                pass
            try:
                db[b"a"] = bad_buf
                print("bad buf val: FAIL")
            except TypeError:
                pass

        print("nonempty bool/len:", bool(db), len(db), db.__bool__(), db.__len__())
        print("sorted keys:", sorted(db.keys()))
        print("in checks:", "a" in db, b"a" in db, "uni \U0001f40d" in db,
              b"missing" in db, db.__contains__(b"a"))
        print("values:", db["a"], db.__getitem__(b"bytes \xbd"), db["uni \U0001f40d"],
              db[b"nul\x00key"])

        # get & setdefault
        print("get present:", db.get("a"))
        print("get missing:", db.get("nope"), db.get("nope", b"def"))
        print("setdefault existing:", db.setdefault("a", b"other"))
        print("setdefault new:", db.setdefault("newk", b"newv"), db[b"newk"])

        # Empty value (supported on GNU gdbm, skipped on Berkeley DB).
        # CPython 3.12's _dbm.setdefault(key) without a 2nd argument passes
        # dptr=NULL to libgdbm_compat (causing _dbm.error on GNU gdbm builds),
        # so pass explicit b"" in the cross-runtime check and test the 1-arg
        # form on apython.
        if ndbm.library != "Berkeley DB":
            db["empty"] = ""
            assert b"empty" in db and db[b"empty"] == b""
            assert db.get(b"empty") == b""
            assert db.setdefault(b"empty") == b""
            assert db.setdefault(b"empty_default", b"") == b""
            assert db[b"empty_default"] == b""
            del db[b"empty"]
            del db[b"empty_default"]
            if sys.implementation.name == "apython":
                assert db.setdefault(b"empty_default_1arg") == b""
                assert db[b"empty_default_1arg"] == b""
                del db[b"empty_default_1arg"]

        del db["newk"]
        print("after del len:", len(db), "newk" in db)
        try:
            del db["newk"]
            print("del missing: FAIL")
        except KeyError:
            print("del missing: KeyError")
        try:
            _ = db["newk"]
            print("get missing sub: FAIL")
        except KeyError:
            print("get missing sub: KeyError")

    # --- closed DB errors ---
    for op in (lambda: db["a"], lambda: db.keys(), lambda: len(db),
               lambda: bool(db), lambda: "a" in db, lambda: db.get("a"),
               lambda: db.setdefault("a", b"x")):
        try:
            op()
            print("closed: FAIL")
        except ndbm.error as e:
            assert str(e) == "DBM object has already been closed", repr(str(e))
    print("closed errors: ok")

    # --- modes: r, w, rw, c, n and invalid flags ---
    for mode in ("r", "w", "rw", "c", "n"):
        with ndbm.open(fn, mode):
            pass
    print("modes: ok")

    for bad in ("", "x", "rf", "cn"):
        try:
            ndbm.open(fn, bad)
            print("bad flag FAIL:", bad)
        except ndbm.error:
            pass
    print("bad flags: ok")

    # --- read-only database refuses writes & deletes ---
    # Redirect fd 2 during the read-only calls because Berkeley DB (used by
    # some CPython builds) prints BDB0111 diagnostics directly to C stderr.
    with ndbm.open(fn, "c") as db:
        db[b"k"] = b"v"
    with ndbm.open(fn, "r") as db:
        saved_fd2 = os.dup(2)
        devnull = os.open(os.devnull, os.O_WRONLY)
        try:
            os.dup2(devnull, 2)
            for fn_op in (
                lambda: db.__setitem__(b"k", b"v2"),
                lambda: db.__delitem__(b"k"),
                lambda: db.__delitem__(b"nope"),
            ):
                try:
                    fn_op()
                    print("ro: FAIL")
                except ndbm.error:
                    pass
        finally:
            os.dup2(saved_fd2, 2)
            os.close(saved_fd2)
            os.close(devnull)
    print("readonly errors: ok")

    # --- path types, nonexisting .filename, embedded NUL ---
    for p in (os.fsencode(fn), FakePath(fn), FakePath(os.fsencode(fn))):
        with ndbm.open(p, "r") as db:
            assert db[b"k"] == b"v"
    print("path types: ok")

    missing = os.path.join(d, "does-not-exist-ndbm")
    try:
        ndbm.open(missing, "r")
        print("nonexisting: FAIL")
    except ndbm.error as e:
        print("nonexisting filename match:", e.filename == missing,
              missing in str(e))

    try:
        ndbm.open(fn + "\x00bad", "c")
        print("nul path: FAIL")
    except ValueError:
        print("nul path: ValueError")

    # --- dbm.whichdb + dbm.open dispatch across backends ---
    print("whichdb ndbm:", dbm.whichdb(fn))
    with dbm.open(fn, "r") as db:
        print("dbm.open ndbm read:", db[b"k"])

    # --- shelve across all pickle protocols and writeback ---
    for proto in range(pickle.HIGHEST_PROTOCOL + 1):
        sfn = os.path.join(d, f"shelf_p{proto}")
        with shelve.open(sfn, protocol=proto) as s:
            s["num"] = 42
            s["tup"] = (1, "two", [3, 4])
        with shelve.open(sfn, flag="r", protocol=proto) as s:
            assert s["num"] == 42
            assert s["tup"] == (1, "two", [3, 4])
            assert sorted(s.keys()) == ["num", "tup"]
    print("shelve protocols 0..5: ok")

    wfn = os.path.join(d, "shelf_wb")
    with shelve.open(wfn, writeback=True) as s:
        s["items"] = [1, 2]
        s["items"].append(3)
    with shelve.open(wfn, flag="r") as s:
        print("shelve writeback:", s["items"])

    # --- multithreaded reads/writes on shared ndbm handle ---
    mt_fn = os.path.join(d, "mt_ndbm")
    with ndbm.open(mt_fn, "n") as db:
        errs = []

        def worker(tid):
            try:
                for i in range(40):
                    k = f"t{tid}_{i}".encode()
                    v = f"v{tid}_{i}".encode()
                    db[k] = v
                    assert db[k] == v
                    assert k in db
            except Exception as exc:
                errs.append(exc)

        threads = [threading.Thread(target=worker, args=(t,)) for t in range(4)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        print("threaded ndbm:", len(errs), len(db))
