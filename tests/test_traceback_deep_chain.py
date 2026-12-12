# A native exception report stops descending when the chain exhausts its
# recursion budget. The original exception still appears in the report.
import subprocess
import sys


code = """
inner = RuntimeError("earliest context")
for _ in range(6000):
    outer = RuntimeError("nested context")
    outer.__context__ = inner
    inner = outer
"""

for cause in ("inner", "ExceptionGroup('group', [inner])"):
    script = code + f'raise ValueError("outermost error") from {cause}'
    result = subprocess.run(
        [sys.executable, "-c", script], capture_output=True, timeout=15,
    )
    assert result.returncode == 1, result.returncode
    assert b"outermost error" in result.stderr
    assert len(result.stderr) < 4096, len(result.stderr)
print("deep exception chain reports the outermost error")
