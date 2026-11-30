"""Differential regression tests for startup __main__ metadata and exit status."""

import os
import py_compile
import signal
import subprocess
import sys
import tempfile


def run_sub(args, stdin_text=None, cwd=None):
    return subprocess.run(
        [sys.executable, *args],
        input=stdin_text,
        text=True,
        capture_output=True,
        cwd=cwd,
    )


probe = (
    "import __main__, sys\n"
    "print('loader=', type(getattr(__main__, '__loader__', None)).__name__)\n"
    "print('file=', getattr(__main__, '__file__', '<MISSING>'))\n"
    "print('cached=', getattr(__main__, '__cached__', '<MISSING>'))\n"
)

# 1. -c and stdin
r = run_sub(["-c", probe])
assert r.returncode == 0, r.stderr
print("-c:", r.stdout.strip().replace("\n", " | "))

r = run_sub([], stdin_text=probe)
assert r.returncode == 0, r.stderr
print("stdin:", r.stdout.strip().replace("\n", " | "))

# 2. Script with relative path -> absolute __file__ and SourceFileLoader
with tempfile.TemporaryDirectory() as td:
    sp = os.path.join(td, "hello.py")
    with open(sp, "w") as f:
        f.write(
            "import __main__, os\n"
            "print('isabs=', os.path.isabs(__main__.__file__))\n"
            "print('base=', os.path.basename(__main__.__file__))\n"
            "print('loader=', type(__main__.__loader__).__name__)\n"
        )
    r = run_sub(["hello.py"], cwd=td)
    assert r.returncode == 0, r.stderr
    print("rel script:", r.stdout.strip().replace("\n", " | "))

    # 3. Compiled .pyc script -> SourcelessFileLoader
    pyc = os.path.join(td, "hello.pyc")
    py_compile.compile(sp, cfile=pyc, doraise=True)
    r = run_sub([pyc])
    assert r.returncode == 0, r.stderr
    print("pyc script:", r.stdout.strip().replace("\n", " | "))

    # 4. -I <dir> does not clobber stdlib on sys.path
    pkgdir = os.path.join(td, "appdir")
    os.mkdir(pkgdir)
    with open(os.path.join(pkgdir, "__main__.py"), "w") as f:
        f.write("import json, sys\nprint('dir_ok=', sys.path[0].endswith('appdir'), hasattr(json, 'dumps'))\n")
    r = run_sub(["-I", pkgdir])
    assert r.returncode == 0, r.stderr
    print("-I dir:", r.stdout.strip())

# 5. -m importlib reports package-cannot-be-directly-executed (not __spec__ is None)
r = run_sub(["-m", "importlib"])
assert r.returncode != 0
print("-m importlib:", "is a package and cannot be directly executed" in r.stderr)

# 6. Unhandled KeyboardInterrupt exits with -SIGINT (-2)
r = run_sub(["-c", "raise KeyboardInterrupt"])
print("sigint rc:", r.returncode == -signal.SIGINT)
