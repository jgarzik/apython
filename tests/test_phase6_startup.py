"""Differential tests for startup config: ._pth, lazy _sre, dlopenflags, -c UTF-8."""

import os
import subprocess
import sys
import tempfile


def test_dlopenflags():
    orig = sys.getdlopenflags()
    assert orig == 2, orig
    sys.setdlopenflags(0x102)
    assert sys.getdlopenflags() == 0x102
    sys.setdlopenflags(orig)
    assert sys.getdlopenflags() == orig
    try:
        sys.setdlopenflags("bad")
        assert False
    except TypeError:
        pass
    try:
        sys.setdlopenflags(1 << 40)
        assert False
    except OverflowError:
        pass
    print("dlopenflags ok")


def test_lazy_sre():
    out = subprocess.check_output(
        [sys.executable, "-S", "-c", "import sys; print('_sre' in sys.modules)"],
        text=True,
    ).strip()
    assert out == "False", out
    out2 = subprocess.check_output(
        [sys.executable, "-S", "-c", "import _sre, sys; print('_sre' in sys.modules)"],
        text=True,
    ).strip()
    assert out2 == "True", out2
    print("lazy_sre ok")


def test_underpth():
    stdlib = os.path.dirname(os.__file__)
    with tempfile.TemporaryDirectory() as d:
        exe = os.path.join(d, os.path.basename(sys.executable))
        os.symlink(sys.executable, exe)
        pth = exe + "._pth"
        with open(pth, "w") as f:
            f.write("# comment\n")
            f.write("sub_dir\n")
            f.write(stdlib + "\n")
            f.write(".\n")
        env = os.environ.copy()
        env["PYTHONPATH"] = "/should/not/appear"
        out = subprocess.check_output(
            [exe, "-c", "import sys; print(sys.flags.no_site, sys.path)"],
            env=env,
            text=True,
        ).strip()
        expected = f"1 [{os.path.join(d, 'sub_dir')!r}, {stdlib!r}, {d!r}]"
        assert out == expected, (out, expected)
    print("underpth ok")


def test_undecodable_c():
    env = os.environ.copy()
    env["LC_ALL"] = "C"
    env["PYTHONCOERCECLOCALE"] = "0"
    p = subprocess.Popen(
        [sys.executable, "-c", b'print("\xff")'],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env=env,
    )
    out, _ = p.communicate()
    assert p.returncode == 1, (p.returncode, out)
    assert out.startswith(b"Unable to decode the command from the command line:"), out
    print("undecodable_c ok")


test_dlopenflags()
test_lazy_sre()
test_underpth()
test_undecodable_c()
