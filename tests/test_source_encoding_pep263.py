import os
import tempfile

# 1. compile() / exec() / eval() on bytes with PEP 263 coding cookie (line 1 & line 2)
for src in (
    b"# -*- coding: cp1252 -*-\nx = '\xe4'\n",
    b"#!/usr/bin/env python3\n# coding=latin-1\nx = '\xe4'\n",
    b"# coding: iso-8859-1\nx = '\xe4'\n",
    b"# coding: cp1252\n# coding: utf-8\nx = '\xe4'\n",
):
    ns = {}
    exec(compile(src, "<t>", "exec"), ns)
    assert ns["x"] == "\xe4", f"compile {src!r}: got {ns['x']!r}"

    ns2 = {}
    exec(src, ns2)
    assert ns2["x"] == "\xe4", f"exec {src!r}: got {ns2['x']!r}"

assert eval(b"# coding: latin-1\n'\xe4'\n") == "\xe4"

# 2. Unknown encoding raises SyntaxError
try:
    compile(b"# coding: nonexistent-encoding-xyz\nx = 1\n", "<t>", "exec")
except SyntaxError:
    pass
else:
    raise AssertionError("unknown encoding did not raise SyntaxError")

# 3. UTF-8 BOM + non-UTF-8 coding cookie raises SyntaxError
try:
    compile(b"\xef\xbb\xbf# coding: latin-1\nx = 1\n", "<t>", "exec")
except SyntaxError:
    pass
else:
    raise AssertionError("BOM + latin-1 cookie did not raise SyntaxError")

# 4. UTF-8 BOM + utf-8 coding cookie succeeds
ns = {}
exec(compile(b"\xef\xbb\xbf# coding: utf-8\nx = '\xc3\xa4'\n", "<t>", "exec"), ns)
assert ns["x"] == "\xe4"

# 5. str source ignores coding cookie
ns = {}
exec(compile("# coding: nonexistent-encoding-xyz\nx = 42\n", "<t>", "exec"), ns)
assert ns["x"] == 42

# 6. Importing a .py file with non-UTF-8 coding cookie
with tempfile.TemporaryDirectory() as td:
    mod_path = os.path.join(td, "pep263_mod.py")
    with open(mod_path, "wb") as f:
        f.write(b"# -*- coding: cp1252 -*-\nVAL = '\xe4'\n")
    import sys
    sys.path.insert(0, td)
    try:
        import pep263_mod
        assert pep263_mod.VAL == "\xe4", repr(pep263_mod.VAL)
    finally:
        sys.path.remove(td)
        sys.modules.pop("pep263_mod", None)

# 7. Running a script directly with non-UTF-8 coding cookie
import subprocess
import sys as _sys

with tempfile.TemporaryDirectory() as td:
    script_path = os.path.join(td, "pep263_script.py")
    with open(script_path, "wb") as f:
        f.write(b"# -*- coding: cp1252 -*-\nprint(repr('\xe4'))\n")
    res = subprocess.run([_sys.executable, script_path], capture_output=True, text=True)
    assert res.returncode == 0, f"rc={res.returncode} stderr={res.stderr!r}"
    assert res.stdout.strip() == "'\\xe4'" or res.stdout.strip() == "'\xe4'", repr(res.stdout)

print("OK")
