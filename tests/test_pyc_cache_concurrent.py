# Interpreters that start together on a cold lib/ each write its .pyc files.
#
# Each writes a temporary and renames it into place.  The temporaries once had
# one name between them, so a process could truncate the file another was about
# to rename, and a third then read an empty .pyc and failed to start.
import os
import shutil
import subprocess
import sys
import tempfile

ROUNDS = 6
AT_ONCE = 12


def start_together(exe, lib):
    """Failures among AT_ONCE interpreters started on an uncached lib."""
    shutil.rmtree(os.path.join(lib, "__pycache__"), ignore_errors=True)
    procs = [subprocess.Popen([exe, "-c", "import collections"],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
             for _ in range(AT_ONCE)]
    return [p.communicate()[0] for p in procs if p.wait() != 0]


failed = []
litter = []
if "apython" in os.path.basename(os.path.realpath(sys.executable)):
    here = os.path.dirname(os.path.realpath(sys.executable))
    with tempfile.TemporaryDirectory() as root:
        exe = shutil.copy2(os.path.realpath(sys.executable),
                           os.path.join(root, "apython"))
        lib = os.path.join(root, "lib")
        shutil.copytree(os.path.join(here, "lib"), lib,
                        ignore=shutil.ignore_patterns("__pycache__", "test"))
        os.symlink(os.path.join(here, "stdlib"), os.path.join(root, "stdlib"))
        for _ in range(ROUNDS):
            failed += start_together(exe, lib)
            cache = os.path.join(lib, "__pycache__")
            litter += [f for f in os.listdir(cache) if not f.endswith(".pyc")]
print("failed:", failed[:3])
print("litter:", litter[:3])
