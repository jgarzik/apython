# Regression test: sys.path includes <prefix>/lib/python312.zip and a standalone
# copied interpreter binary with only stdlib (no lib-dynload) boots under -S.
import os
import shutil
import subprocess
import sys
import tempfile

# 1. sys.path contains pythonXY.zip
zip_name = f"python{sys.version_info.major}{sys.version_info.minor}.zip"
print("has_zip_entry:", any(p.endswith(zip_name) for p in sys.path))

# 2. Copied binary with only stdlib (os.py landmark) boots under -S and reports
#    <non_installed_dir>/<platlibdir>/pythonXY.zip on sys.path.
tmp = tempfile.mkdtemp(prefix="apy_zippath_")
try:
    bindir = os.path.join(tmp, "bin")
    libdir = os.path.join(tmp, sys.platlibdir, f"python{sys.version_info.major}.{sys.version_info.minor}")
    os.makedirs(bindir)
    os.makedirs(libdir)
    exe_name = os.path.basename(sys.executable)
    exe_copy = os.path.join(bindir, exe_name)
    shutil.copy2(sys.executable, exe_copy)

    # Symlink stdlib entries into libdir (same os.py landmark as test_venv)
    stdlib_dir = os.path.dirname(os.__file__)
    for name in os.listdir(stdlib_dir):
        if name in ("site-packages", "__pycache__"):
            continue
        os.symlink(os.path.join(stdlib_dir, name), os.path.join(libdir, name))

    env = {"PATH": os.environ.get("PATH", "")}
    proc = subprocess.run(
        [exe_copy, "-S", "-c", "import sys; print(repr(sys.path))"],
        env=env,
        capture_output=True,
        text=True,
    )
    expected_zip = os.path.realpath(os.path.join(tmp, sys.platlibdir, zip_name))
    print("rc:", proc.returncode)
    out = proc.stdout.strip()
    print("zip_in_path:", expected_zip in out or os.path.join(tmp, sys.platlibdir, zip_name) in out)
finally:
    shutil.rmtree(tmp, ignore_errors=True)
