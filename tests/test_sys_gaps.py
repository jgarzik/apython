# sys conformance gaps:
# 1. sys.tracebacklimit clamps huge positive ints to unbounded and huge
#    negative ints to 0 (no truncation modulo 2**63).
# 2. User data attached to sys (sys.x = C()) does not run __del__ after
#    sys.__dict__ is torn down at process exit.
import subprocess
import sys

# --- 1. sys.tracebacklimit with huge positive and negative ints
code_tb = """import sys
def f1():
    1 / 0
def f2():
    f1()
sys.tracebacklimit = %s
f2()
"""
for expr in ("1 << 1000", "-1 << 1000", "2", "0"):
    p = subprocess.run([sys.executable, "-c", code_tb % expr],
                       capture_output=True, text=True)
    lines = p.stderr.splitlines()
    print(expr, len(lines), lines[0], lines[-1])

# --- 2. sys.x = C() ignored during post-finalization teardown
code_sys_x = """import struct, sys
class C:
    def __init__(self):
        self.pack = struct.pack
    def __del__(self):
        self.pack('I', -42)
sys.x = C()
"""
p = subprocess.run([sys.executable, "-c", code_sys_x],
                   capture_output=True, text=True)
print("sys.x:", p.returncode, repr(p.stdout), repr(p.stderr))
print("done")
