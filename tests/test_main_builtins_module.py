# __main__.__builtins__ is the builtins module (not builtins.__dict__), so
# deleting __builtins__.__import__ raises ImportError on subsequent imports.

import builtins
import subprocess
import sys

assert __builtins__ is builtins, type(__builtins__)

proc = subprocess.run(
    [sys.executable, "-c", "del __builtins__.__import__; import os"],
    capture_output=True,
    text=True,
)
assert proc.returncode != 0
assert "ImportError" in proc.stderr, proc.stderr
print("OK")
