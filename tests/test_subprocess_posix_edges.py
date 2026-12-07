# Subprocess and POSIX process-creation edge cases:
# 1. os.abort() terminates the process with SIGABRT.
# 2. subprocess extra_groups validates uint32 gid_t bounds with ValueError.
# 3. subprocess preexec_fn at interpreter shutdown raises RuntimeError.
# 4. subprocess preexec_fn raising an exception with surrogates reports
#    SubprocessError('Exception occurred in preexec_fn.').
# 5. subprocess preserves undecodable bytes in env keys/values across execve.

import os
import signal
import subprocess
import sys

# 1. os.abort()
p = subprocess.Popen([sys.executable, "-c", "import os; os.abort()"])
p.wait()
print("abort_sig:", -p.returncode == signal.SIGABRT, hasattr(os, "abort"))

# 2. extra_groups invalid gid_t values
for bad in ([-1], [1 << 32], [1 << 64]):
    try:
        subprocess.check_call([sys.executable, "-c", "pass"], extra_groups=bad)
        print("gids_err:", bad, "NO_ERROR")
    except Exception as e:
        print("gids_err:", bad, type(e).__name__)

# 3. preexec_fn at interpreter shutdown
code = f"""
import subprocess
def dummy():
    pass
class AtFin:
    def __del__(self):
        print("OK")
        subprocess.Popen({[sys.executable, '-c', 'pass']!r}, preexec_fn=dummy)
        print("SHOULD_NOT_RUN")
x = AtFin()
"""
r = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True)
print("preexec_shutdown:", r.returncode, r.stdout.strip(),
      "preexec_fn not supported at interpreter shutdown" in r.stderr)

# 4. preexec_fn raising an exception containing lone surrogates
def bad_preexec():
    raise ValueError("surrogate:\udcff")

try:
    subprocess.call([sys.executable, "-c", "pass"], preexec_fn=bad_preexec)
    print("preexec_surr: NO_ERROR")
except Exception as e:
    print("preexec_surr:", type(e).__name__, str(e))

# 5. Undecodable bytes in env keys and values (both str with surrogates & bytes)
for key, val in (("APY_TEST_ENV", "abc\udcff"), ("APY_TEST_ENV\udcff", "42")):
    env = os.environ.copy()
    env[key] = val
    env["LC_ALL"] = "C"
    script = f"import os; print(ascii(os.getenv({key!r})))"
    out = subprocess.check_output([sys.executable, "-c", script], env=env).strip()
    print("env_str:", key.encode("ascii", "surrogateescape"),
          out.decode("ascii") == ascii(val))

    bkey = key.encode("ascii", "surrogateescape")
    bval = val.encode("ascii", "surrogateescape")
    benv = {os.fsencode(k): os.fsencode(v) for k, v in os.environ.items()}
    benv[bkey] = bval
    benv[b"LC_ALL"] = b"C"
    bscript = f"import os; print(ascii(os.getenvb({bkey!r})))"
    bout = subprocess.check_output([sys.executable, "-c", bscript], env=benv).strip()
    print("env_bytes:", bkey, bout.decode("ascii") == ascii(bval))
