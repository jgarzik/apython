# At interpreter shutdown, __main__ and imported modules must be released and
# cycle-collected while sys and builtins remain intact so __del__ finalizers
# on module globals (including cyclic ones and after SystemExit) execute and
# flush stdout/stderr cleanly.

import os
import subprocess
import sys
import tempfile


def run_code(code, extra_env=None):
    env = os.environ.copy()
    if extra_env:
        env.update(extra_env)
    p = subprocess.run([sys.executable, "-c", code],
                       capture_output=True, text=True, env=env)
    return p.returncode, p.stdout.strip(), p.stderr.strip()


# 1. Cyclic __del__ in __main__
rc, out, err = run_code("""
class C:
    def __del__(self):
        print('main_cycle_del')
l = [C()]
l.append(l)
""")
print("main_cycle", rc, out, err)

# 2. Cyclic __del__ in an ordinary imported module
with tempfile.TemporaryDirectory() as tmp:
    mod_path = os.path.join(tmp, "gctest_mod.py")
    with open(mod_path, "w") as f:
        f.write("""
class C:
    def __del__(self):
        print('mod_cycle_del')
l = [C()]
l.append(l)
""")
    rc, out, err = run_code(f"import sys; sys.path.insert(0, {tmp!r}); import gctest_mod")
    print("mod_cycle", rc, out, err)

# 3. Global cyclic __del__ after SystemExit(0)
rc, out, err = run_code("""
class C:
    def __del__(self):
        print('sysexit_del')
a = C()
a.link = a
raise SystemExit(0)
""")
print("sysexit", rc, out, err)

# 4. logging.exception inside __main__ __del__
rc, out, err = run_code("""
import logging
class A:
    def __del__(self):
        try:
            raise ValueError("boom_in_del")
        except Exception:
            logging.exception("logged_in_del")
a = A()
""")
print("logging_del", rc, "logged_in_del" in err, "ValueError: boom_in_del" in err)

# 5. TextIOWrapper creation inside __main__ __del__
rc, out, err = run_code("""
import io
class A:
    def __del__(self):
        t = io.TextIOWrapper(io.BytesIO(), encoding='utf-8')
        t.close()
        print('textio_ok')
a = A()
""")
print("textio_del", rc, out, err)

# 6. Import inside Stage 2 shutdown __del__ must raise ImportError (not re-import)
rc, out, err = run_code("""
import json
class C:
    def __del__(self):
        try:
            import json
            print('REIMPORTED')
        except ImportError as e:
            print('IMPORT_BLOCKED', 'meta_path' in str(e))
c = C()
c.self_ref = c
json._apy_cycle = c
""")
print("shutdown_import_blocked", rc, out, err)

# 7. Unclosed text file in cyclic __main__ reports TextIOWrapper (not FileIO)
#    and does not re-import tracemalloc to print an extra hint line.
p = subprocess.run([sys.executable, "-W", "always", "-c",
                    "def g(): pass\nf = open('/etc/hostname')"],
                   capture_output=True, text=True)
lines = [ln for ln in p.stderr.strip().splitlines() if ln]
print("shutdown_textio_warn", p.returncode, len(lines),
      len(lines) == 1 and lines[0].startswith("sys:1: ResourceWarning: unclosed file <_io.TextIOWrapper"))
