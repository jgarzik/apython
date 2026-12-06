"""Regression tests for POSIX/os conformance fixes (PEP 383, sendfile kwargs,
eventfd_write u64, pathconf, setuid/setgid overflow, execv/spawnve, unsetenv,
device_encoding, xattr OSError.filename, DirEntry pickle, utime args)."""

import errno
import os
import pickle
import shutil
import sys
import tempfile


def test_pep383_surrogateescape_paths():
    tmp = tempfile.mkdtemp(prefix="apy_pep383_")
    try:
        sub_bytes = os.path.join(os.fsencode(tmp), b"dir-\xff")
        sub_str = os.fsdecode(sub_bytes)
        os.mkdir(sub_str)
        assert os.path.isdir(sub_bytes)
        fn_bytes = os.path.join(sub_bytes, b"file-\xfe.txt")
        fn_str = os.fsdecode(fn_bytes)
        fd = os.open(fn_bytes, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        os.close(fd)
        assert os.listdir(sub_str) == [os.fsdecode(b"file-\xfe.txt")]
        assert os.listdir(sub_bytes) == [b"file-\xfe.txt"]
        with open(fn_str, "rb") as f:
            assert f.read() == b""
        st = os.stat(fn_str)
        assert st.st_size == 0
        os.statvfs(sub_str)
    finally:
        shutil.rmtree(tmp)


def test_eventfd_write_u64():
    if hasattr(os, "eventfd"):
        fd = os.eventfd(0, os.EFD_NONBLOCK)
        try:
            big = (1 << 64) - 2
            os.eventfd_write(fd, big)
            assert os.eventfd_read(fd) == big
            try:
                os.eventfd_write(fd, 1 << 64)
                assert False
            except OverflowError:
                pass
            try:
                os.eventfd_write(fd, -1)
                assert False
            except (ValueError, OverflowError):
                pass
        finally:
            os.close(fd)


def test_pathconf():
    assert hasattr(os, "pathconf")
    v = os.pathconf(".", "PC_NAME_MAX")
    assert isinstance(v, int) and v > 0
    fd = os.open(".", os.O_RDONLY)
    os.close(fd)
    try:
        os.pathconf(fd, "PC_NAME_MAX")
        assert False
    except OSError as exc:
        assert exc.errno == errno.EBADF


def test_sendfile_kwargs():
    tmp = tempfile.mkdtemp(prefix="apy_sf_")
    try:
        p1 = os.path.join(tmp, "in.bin")
        p2 = os.path.join(tmp, "out.bin")
        with open(p1, "wb") as f:
            f.write(b"0123456789abcdef")
        fd_in = os.open(p1, os.O_RDONLY)
        fd_out = os.open(p2, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            n = os.sendfile(out_fd=fd_out, in_fd=fd_in, offset=4, count=6)
            assert n == 6
        finally:
            os.close(fd_in)
            os.close(fd_out)
        with open(p2, "rb") as f:
            assert f.read() == b"456789"
    finally:
        shutil.rmtree(tmp)


def test_setuid_setgid_overflow():
    for fn in (os.setuid, os.setgid):
        try:
            fn(1 << 32)
            assert False, f"expected OverflowError for {fn}"
        except OverflowError:
            pass


def test_execv_bad_arglist_and_spawnve_bytes():
    for bad in ((), [], ("",), [""]):
        try:
            os.execv("nonexistent_prog_xyz", bad)
            assert False
        except ValueError:
            pass
    try:
        os.execvpe("nonexistent_prog_xyz", [], None)
        assert False
    except ValueError:
        pass
    prog = os.fsencode(sys.executable)
    rc = os.spawnve(
        os.P_WAIT,
        prog,
        [prog, b"-c", b"import sys; sys.exit(17)"],
        {b"APY_SPAWN_TEST": b"1"},
    )
    assert rc == 17


def test_unsetenv_errors():
    for name in ("", "=name", "na=me", "name="):
        try:
            os.unsetenv(name)
            assert False, f"expected OSError/ValueError for {name!r}"
        except (OSError, ValueError):
            pass


def test_xattr_oserror_filename():
    if hasattr(os, "listxattr"):
        missing = b"nonexistent_apy_xattr_\xe7\xf0"
        for fn, extra in (
            (os.listxattr, ()),
            (os.getxattr, ("user.test",)),
            (os.setxattr, ("user.test", b"v")),
            (os.removexattr, ("user.test",)),
        ):
            try:
                fn(missing, *extra)
                assert False
            except OSError as err:
                assert err.filename is missing, f"{fn}: {err.filename!r}"


def test_direntry_unpicklable():
    with os.scandir(".") as it:
        entry = next(it)
    try:
        pickle.dumps(entry)
        assert False
    except TypeError:
        pass


def test_utime_invalid_args():
    tmp = tempfile.mkdtemp(prefix="apy_utime_")
    try:
        p = os.path.join(tmp, "f")
        with open(p, "wb") as f:
            f.write(b"x")
        for kw in ({"times": [5, 5]}, {"ns": [5, 5]}):
            try:
                os.utime(p, **kw)
                assert False
            except TypeError:
                pass
    finally:
        shutil.rmtree(tmp)


if __name__ == "__main__":
    test_pep383_surrogateescape_paths()
    test_eventfd_write_u64()
    test_pathconf()
    test_sendfile_kwargs()
    test_setuid_setgid_overflow()
    test_execv_bad_arglist_and_spawnve_bytes()
    test_unsetenv_errors()
    test_xattr_oserror_filename()
    test_direntry_unpicklable()
    test_utime_invalid_args()
    print("OK")
