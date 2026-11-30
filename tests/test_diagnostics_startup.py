import os
import subprocess
import sys


code = """
import faulthandler
import tracemalloc
print(faulthandler.is_enabled(), tracemalloc.is_tracing(),
      tracemalloc.get_traceback_limit())
"""
env = dict(os.environ)
for key in ("PYTHONFAULTHANDLER", "PYTHONTRACEMALLOC", "PYTHONDEVMODE"):
    env.pop(key, None)
configured = dict(env, PYTHONFAULTHANDLER="0", PYTHONTRACEMALLOC="5")

for flags, settings in (
    ([], env),
    (["-X", "dev"], env),
    (["-X", "faulthandler", "-X", "tracemalloc"], env),
    ([], configured),
    (["-X", "tracemalloc=0"], configured),
    (["-X", "tracemalloc=3", "-X", "tracemalloc=4"], configured),
    (["-E"], configured),
    (["-I", "-X", "tracemalloc=2"], configured),
):
    result = subprocess.run([sys.executable, *flags, "-c", code], env=settings,
                            capture_output=True, timeout=10)
    print(result.returncode, result.stdout.decode().strip())

for flags, settings in (
    (["-X", "tracemalloc=-1"], env),
    (["-X", "tracemalloc=65536"], env),
    ([], dict(env, PYTHONTRACEMALLOC="invalid")),
):
    result = subprocess.run([sys.executable, *flags, "-c", code], env=settings,
                            capture_output=True, timeout=10)
    print(result.returncode != 0, result.stdout == b"",
          b"number of frames" in result.stderr)
