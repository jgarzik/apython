# Tests for:
# - _hashlib.openssl_* constructors wrapped as builtin_function_or_method
# - PYTHONMALLOC env var (malloc, default, pymalloc, unknown fatal, -E ignore)
# - lib/ module namespace hygiene (faulthandler, _imp, _posixsubprocess, mmap, _io)
# - _socket.AF_DECnet

import _hashlib
import _imp
import _io
import _posixsubprocess
import _socket
import faulthandler
import hashlib
import hmac
import mmap
import os
import subprocess
import sys

# 1. _hashlib.openssl_* constructor type & hmac custom callable path
print("openssl_sha256 type:", type(_hashlib.openssl_sha256).__name__)
print("lambda is openssl_sha256 type:", isinstance(lambda: None, type(_hashlib.openssl_sha256)))
h1 = hmac.new(b"key", b"msg", hashlib.sha256).hexdigest()
h2 = hmac.new(b"key", b"msg", lambda: hashlib.sha256()).hexdigest()
print("hmac match:", h1 == h2)

# 2. PYTHONMALLOC
base_env = os.environ.copy()
for val in ("malloc", "default", "pymalloc", "malloc_debug", "pymalloc_debug", "debug"):
    env = base_env.copy()
    env["PYTHONMALLOC"] = val
    r = subprocess.run([sys.executable, "-c", "print(1+1)"], env=env, capture_output=True, text=True)
    assert r.returncode == 0 and r.stdout.strip() == "2", (val, r.returncode, r.stdout, r.stderr)
print("PYTHONMALLOC valid: ok")

env = base_env.copy()
env["PYTHONMALLOC"] = "bogus_alloc"
r_bad = subprocess.run([sys.executable, "-c", "pass"], env=env, capture_output=True, text=True)
print("PYTHONMALLOC bogus rc!=0:", r_bad.returncode != 0, "has msg:", "PYTHONMALLOC" in r_bad.stderr)

r_ign = subprocess.run([sys.executable, "-E", "-c", "print('ok')"], env=env, capture_output=True, text=True)
print("PYTHONMALLOC -E ignored:", r_ign.returncode == 0 and r_ign.stdout.strip() == "ok")

# 3. Module namespace hygiene (no leaked non-underscore helper names)
for mod, forbidden in (
    (faulthandler, ("index", "signal", "sys")),
    (_imp, ("sys",)),
    (_posixsubprocess, ("posix",)),
    (mmap, ("SEEK_SET", "SEEK_CUR", "SEEK_END")),
    (_io, ("IOBase", "RawIOBase", "BufferedIOBase", "TextIOBase", "SEEK_SET", "SEEK_CUR", "SEEK_END", "abc")),
):
    leaked = [n for n in forbidden if hasattr(mod, n)]
    print(mod.__name__, "leaked:", leaked)

# 4. _socket.AF_DECnet
print("AF_DECnet:", _socket.AF_DECnet)
