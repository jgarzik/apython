"""Parity tests for -X importtime, PYTHONPROFILEIMPORTTIME, PYTHONPLATLIBDIR, and PEP 538 C locale coercion."""

import os
import re
import subprocess
import sys
import sysconfig


def _run(args, env_overrides=None):
    env = dict(os.environ)
    for k in ("PYTHONPROFILEIMPORTTIME", "PYTHONPLATLIBDIR", "PYTHONCOERCECLOCALE",
              "PYTHONUTF8", "PYTHONIOENCODING", "LC_ALL", "LC_CTYPE", "LANG"):
        env.pop(k, None)
    if env_overrides:
        env.update(env_overrides)
    return subprocess.run(
        [sys.executable] + args,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )


def test_importtime():
    r = _run(["-X", "importtime", "-c", "import json"])
    assert r.returncode == 0, r.stderr
    lines = r.stderr.splitlines()
    assert lines and lines[0] == "import time: self [us] | cumulative | imported package", lines[:3]
    pat = re.compile(r"^import time:\s+\d+\s+\|\s+\d+\s+\|\s+\S+")
    assert all(pat.match(l) for l in lines[1:]), lines[1:5]
    assert any(l.rstrip().endswith("json") for l in lines[1:]), lines

    # Env var PYTHONPROFILEIMPORTTIME=1
    r2 = _run(["-c", "import json"], {"PYTHONPROFILEIMPORTTIME": "1"})
    assert r2.returncode == 0, r2.stderr
    lines2 = r2.stderr.splitlines()
    assert lines2 and lines2[0] == "import time: self [us] | cumulative | imported package", lines2[:3]
    assert any(l.rstrip().endswith("json") for l in lines2[1:]), lines2

    # -E ignores PYTHONPROFILEIMPORTTIME
    r3 = _run(["-E", "-c", "import json"], {"PYTHONPROFILEIMPORTTIME": "1"})
    assert r3.returncode == 0, r3.stderr
    assert "import time:" not in r3.stderr, r3.stderr


def test_pythonplatlibdir():
    pypath = os.pathsep.join(p for p in sys.path if p)
    r = _run(["-c", "import sys; print(sys.platlibdir)"],
             {"PYTHONPLATLIBDIR": "customlib64", "PYTHONPATH": pypath})
    assert r.returncode == 0, r.stderr
    assert r.stdout.strip() == "customlib64", r.stdout

    # -E ignores PYTHONPLATLIBDIR
    r2 = _run(["-E", "-c", "import sys; print(sys.platlibdir)"],
              {"PYTHONPLATLIBDIR": "customlib64"})
    assert r2.returncode == 0, r2.stderr
    assert r2.stdout.strip() != "customlib64", r2.stdout


def test_c_locale_coercion():
    assert sysconfig.get_config_var("PY_COERCE_C_LOCALE") == 1

    script = "import os, sys; print(sys.getfilesystemencoding(), os.environ.get('LC_CTYPE'))"

    # Default: LC_CTYPE=C coerced to C.UTF-8 (or C.utf8 / UTF-8)
    r = _run(["-X", "utf8=0", "-c", script], {"LC_CTYPE": "C"})
    assert r.returncode == 0, r.stderr
    fsenc, lc = r.stdout.strip().split()
    assert fsenc == "utf-8", r.stdout
    assert lc in ("C.UTF-8", "C.utf8", "UTF-8"), r.stdout
    assert r.stderr == "", r.stderr

    # PYTHONCOERCECLOCALE=warn emits CLI coercion warning
    r2 = _run(["-X", "utf8=0", "-c", script], {"LC_CTYPE": "C", "PYTHONCOERCECLOCALE": "warn"})
    assert r2.returncode == 0, r2.stderr
    assert "Python detected LC_CTYPE=C: LC_CTYPE coerced to " in r2.stderr, r2.stderr

    # PYTHONCOERCECLOCALE=0 disables coercion
    r3 = _run(["-X", "utf8=0", "-c", script], {"LC_CTYPE": "C", "PYTHONCOERCECLOCALE": "0"})
    assert r3.returncode == 0, r3.stderr
    assert r3.stdout.strip() == "ascii C", r3.stdout
    assert r3.stderr == "", r3.stderr

    # LC_ALL=C prevents coercion and warns when PYTHONCOERCECLOCALE=warn
    r4 = _run(["-X", "utf8=0", "-c", script], {"LC_ALL": "C", "PYTHONCOERCECLOCALE": "warn"})
    assert r4.returncode == 0, r4.stderr
    assert r4.stdout.strip() == "ascii None", r4.stdout
    assert "Python runtime initialized with LC_CTYPE=C" in r4.stderr, r4.stderr


test_importtime()
test_pythonplatlibdir()
test_c_locale_coercion()
print("OK")
