import signal
import subprocess
import sys


code = """
import ctypes
import faulthandler
import resource

resource.setrlimit(resource.RLIMIT_CORE, (0, 0))

def crash():
    ctypes.memset(0, 0, 1)

faulthandler.enable(all_threads=False)
crash()
"""
result = subprocess.run([sys.executable, "-E", "-c", code],
                        capture_output=True, timeout=10)
print(result.returncode == -signal.SIGSEGV)
print(b"Fatal Python error: Segmentation fault" in result.stderr)
print(b"Stack (most recent call first):" in result.stderr)
print(b'  File "<string>", line 9 in crash' in result.stderr)

code = """
import faulthandler

def caf\u00e9():
    faulthandler.dump_traceback(all_threads=False)

caf\u00e9()
"""
result = subprocess.run([sys.executable, "-E", "-c", code],
                        capture_output=True, timeout=10)
print(result.returncode)
print(result.stderr.decode("ascii").rstrip())
