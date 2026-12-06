# Stand-in C modules (lib/_warnings.py, lib/_io.py) must not leak internal
# Python frames into exception tracebacks or tracemalloc allocation stacks.

import os
import re
import subprocess
import sys
import tempfile
import warnings

# 1. warnings.warn with error action leaves no _warnings frame in __traceback__
with warnings.catch_warnings():
    warnings.simplefilter("error", DeprecationWarning)
    try:
        warnings.warn("boom", DeprecationWarning)
        assert False
    except DeprecationWarning as e:
        print("tb_next:", e.__traceback__.tb_next is None)

# 2. Subprocess -Werror overriding PYTHONWARNINGS produces clean traceback
env = os.environ.copy()
env["PYTHONWARNINGS"] = "default::DeprecationWarning"
env["PYTHONDEVMODE"] = ""
proc = subprocess.run(
    [
        sys.executable,
        "-Werror::DeprecationWarning",
        "-c",
        "import sys, warnings; sys.stdout.write(str(sys.warnoptions)); "
        "warnings.warn('Message', DeprecationWarning)",
    ],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    env=env,
)
print("rc:", proc.returncode != 0)
print("stdout:", proc.stdout.decode("utf-8"))
print("stderr_lines:", proc.stderr.decode("utf-8").splitlines())

# 3. ResourceWarning with -X tracemalloc=2 shows caller frames, not _io.py
fd, path = tempfile.mkstemp(suffix=".py")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(
            "def func():\n"
            "    f = open(__file__, 'rb')\n"
            "    f = None\n"
            "func()\n"
        )
    proc2 = subprocess.run(
        [sys.executable, "-Wd", "-X", "tracemalloc=2", path],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    err = re.sub(r"<.*>", "<...>", proc2.stderr.strip())
    err = err.replace(os.path.abspath(path), "<TESTFILE>")
    print("tm_rc:", proc2.returncode)
    print("tm_err:")
    print(err)
finally:
    os.unlink(path)
