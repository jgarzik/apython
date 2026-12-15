"""Parity tests for native libc-NSS pwd and grp modules."""

import grp
import pwd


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


def test_pwd_surface_and_types():
    assert "os" not in dir(pwd)
    assert "_entries" not in dir(pwd)
    assert pwd.struct_passwd.n_fields == 7
    assert pwd.struct_passwd.n_sequence_fields == 7
    assert pwd.struct_passwd.n_unnamed_fields == 0
    _check_raises(TypeError, type, "Sub", (pwd.struct_passwd,), {})

    p = pwd.struct_passwd(("a", "x", 1, 2, "g", "/d", "/s"))
    assert isinstance(p, tuple)
    assert len(p) == 7
    assert (p.pw_name, p.pw_passwd, p.pw_uid, p.pw_gid, p.pw_gecos, p.pw_dir, p.pw_shell) == (
        "a", "x", 1, 2, "g", "/d", "/s"
    )
    assert repr(p) == (
        "pwd.struct_passwd(pw_name='a', pw_passwd='x', pw_uid=1, pw_gid=2, "
        "pw_gecos='g', pw_dir='/d', pw_shell='/s')"
    )


def test_pwd_lookups_and_errors():
    entries = pwd.getpwall()
    assert isinstance(entries, list) and len(entries) > 0
    root = pwd.getpwuid(0)
    assert root.pw_uid == 0
    assert pwd.getpwnam(root.pw_name).pw_uid == 0

    class Idx:
        def __index__(self):
            return 0

    assert pwd.getpwuid(Idx()) == root

    # Positional-only in CPython
    _check_raises(TypeError, pwd.getpwuid, uid=0)
    _check_raises(TypeError, pwd.getpwnam, name="root")
    _check_raises(TypeError, pwd.getpwuid, 3.14)
    _check_raises(TypeError, pwd.getpwnam, b"root")
    _check_raises(ValueError, pwd.getpwnam, "a\x00b")
    _check_raises(KeyError, pwd.getpwuid, -1)
    _check_raises(KeyError, pwd.getpwuid, -2)
    _check_raises(KeyError, pwd.getpwuid, 2**32)
    _check_raises(KeyError, pwd.getpwuid, 2**128)
    _check_raises(KeyError, pwd.getpwuid, -2**128)
    _check_raises(KeyError, pwd.getpwnam, "__nonexistent_apython_user_xyz__")


def test_grp_surface_and_types():
    assert "_entries" not in dir(grp)
    assert grp.struct_group.n_fields == 4
    assert grp.struct_group.n_sequence_fields == 4
    assert grp.struct_group.n_unnamed_fields == 0
    _check_raises(TypeError, type, "Sub", (grp.struct_group,), {})

    g = grp.struct_group(("g", "x", 1, ["u1", "u2"]))
    assert isinstance(g, tuple)
    assert len(g) == 4
    assert (g.gr_name, g.gr_passwd, g.gr_gid, g.gr_mem) == ("g", "x", 1, ["u1", "u2"])
    assert repr(g) == "grp.struct_group(gr_name='g', gr_passwd='x', gr_gid=1, gr_mem=['u1', 'u2'])"


def test_grp_lookups_and_errors():
    entries = grp.getgrall()
    assert isinstance(entries, list) and len(entries) > 0
    g0 = grp.getgrgid(0)
    assert g0.gr_gid == 0
    assert grp.getgrnam(g0.gr_name).gr_gid == 0

    # Keyword arguments accepted in CPython grp.getgrgid(id=...) / getgrnam(name=...)
    assert grp.getgrgid(id=0) == g0
    assert grp.getgrnam(name=g0.gr_name).gr_gid == 0

    class Idx:
        def __index__(self):
            return 0

    assert grp.getgrgid(Idx()) == g0

    _check_raises(TypeError, grp.getgrgid, 3.14)
    _check_raises(TypeError, grp.getgrgid, bad=0)
    _check_raises(TypeError, grp.getgrnam, b"root")
    _check_raises(TypeError, grp.getgrnam, bad="root")
    _check_raises(ValueError, grp.getgrnam, "a\x00b")
    _check_raises(KeyError, grp.getgrgid, -1)
    _check_raises(OverflowError, grp.getgrgid, -2)
    _check_raises(OverflowError, grp.getgrgid, 2**32)
    _check_raises(OverflowError, grp.getgrgid, 2**128)
    _check_raises(OverflowError, grp.getgrgid, -2**128)
    _check_raises(KeyError, grp.getgrnam, "__nonexistent_apython_group_xyz__")


test_pwd_surface_and_types()
test_pwd_lookups_and_errors()
test_grp_surface_and_types()
test_grp_lookups_and_errors()
print("OK")
