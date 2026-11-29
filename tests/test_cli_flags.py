import os
import subprocess
import sys
import tempfile
import zipfile

PY = sys.executable


def run(*args, **kw):
    return subprocess.run(
        [PY, *args],
        capture_output=True,
        text=True,
        **kw,
    )


# Attached -c, -X, -W
r = run("-Xutf8", "-Wd", "-cprint(123)")
assert r.returncode == 0 and r.stdout.strip() == "123", (r.returncode, r.stdout, r.stderr)

r = run("-X", "foo=bar", "-c", "import sys; print(sys._xoptions.get('foo'))")
assert r.returncode == 0 and r.stdout.strip() == "bar", (r.returncode, r.stdout, r.stderr)

r = run("-Xfoo=baz", "-c", "import sys; print(sys._xoptions.get('foo'))")
assert r.returncode == 0 and r.stdout.strip() == "baz", (r.returncode, r.stdout, r.stderr)

# -V and -VV
r = run("-V")
assert r.returncode == 0 and r.stdout.startswith("Python 3.12"), (r.returncode, r.stdout, r.stderr)
r = run("-VV")
assert r.returncode == 0 and r.stdout.startswith("Python 3.12"), (r.returncode, r.stdout, r.stderr)

# --help-env, --help-xoptions, --help-all
for flag in ("--help-env", "--help-xoptions", "--help-all"):
    r = run(flag)
    assert r.returncode == 0 and len(r.stdout) > 20, (flag, r.returncode, r.stdout)

# --check-hash-based-pycs
for mode in ("default", "always", "never"):
    r = run("--check-hash-based-pycs", mode, "-c", "print('ok')")
    assert r.returncode == 0 and r.stdout.strip() == "ok", (mode, r.returncode, r.stderr)

# Attached -m
r = run("-mbase64", "-d", input="aGVsbG8=")
assert r.returncode == 0 and r.stdout == "hello", (r.returncode, r.stdout, r.stderr)

# -x skips first line
with tempfile.TemporaryDirectory() as td:
    p = os.path.join(td, "skip.py")
    with open(p, "w") as f:
        f.write("NOT VALID PYTHON !!!\nprint('after_first_line')\n")
    r = run("-x", p)
    assert r.returncode == 0 and r.stdout.strip() == "after_first_line", (r.returncode, r.stdout, r.stderr)

    # Running a directory with __main__.py
    pkg = os.path.join(td, "mydir")
    os.mkdir(pkg)
    with open(os.path.join(pkg, "__main__.py"), "w") as f:
        f.write("import sys; print('dir_main', sys.argv[1:])\n")
    r = run(pkg, "a", "b")
    assert r.returncode == 0 and r.stdout.strip() == "dir_main ['a', 'b']", (r.returncode, r.stdout, r.stderr)

    # Running a zip archive with __main__.py
    zp = os.path.join(td, "app.zip")
    with zipfile.ZipFile(zp, "w") as zf:
        zf.writestr("__main__.py", "import sys; print('zip_main', sys.argv[1:])\n")
    r = run(zp, "x")
    assert r.returncode == 0 and r.stdout.strip() == "zip_main ['x']", (r.returncode, r.stdout, r.stderr)

    # Missing script exits with code 2
    r = run(os.path.join(td, "does_not_exist.py"))
    assert r.returncode == 2, (r.returncode, r.stderr)

print("cli_flags_ok")
