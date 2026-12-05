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

code = """
import ctypes
import faulthandler

def wait():
    ctypes.CDLL(None).usleep(300000)

faulthandler.dump_traceback_later(30)
faulthandler.dump_traceback_later(0.05)
wait()
faulthandler.cancel_dump_traceback_later()
faulthandler.cancel_dump_traceback_later()
"""
result = subprocess.run([sys.executable, "-E", "-c", code],
                        capture_output=True, timeout=10)
print(result.returncode)
print(result.stderr.count(b"Timeout (0:00:00.050000)!") == 1)
print(b'  File "<string>", line 6 in wait' in result.stderr)

code = """
import faulthandler
import resource

resource.setrlimit(resource.RLIMIT_CORE, (0, 0))

def overflow():
    faulthandler._stack_overflow()

faulthandler.enable(all_threads=False)
overflow()
"""
result = subprocess.run([sys.executable, "-E", "-c", code],
                        capture_output=True, timeout=10)
print(result.returncode == -signal.SIGSEGV)
print(b"Fatal Python error: Segmentation fault" in result.stderr)
print(b'  File "<string>", line 8 in overflow' in result.stderr)

code = """
import faulthandler
import time

def wait():
    for _ in range(2):
        faulthandler.dump_traceback_later(0.05)
        time.sleep(0.15)
        faulthandler.cancel_dump_traceback_later()

wait()
"""
result = subprocess.run([sys.executable, "-E", "-c", code],
                        capture_output=True, timeout=10)
print(result.returncode)
print(result.stderr.count(b'  File "<string>", line 8 in wait') == 2)

code = """
import faulthandler
import threading

ready = threading.Event()
done = threading.Event()

def worker():
    ready.set()
    done.wait()

t = threading.Thread(target=worker)
t.start()
ready.wait()
faulthandler.dump_traceback(all_threads=True)
done.set()
t.join()
"""
result = subprocess.run([sys.executable, "-E", "-c", code],
                        capture_output=True, timeout=10)
print(result.returncode)
print(b"_thread.py" not in result.stderr)
print(b"in worker" in result.stderr)
