"""Differential test: import bridge frames must not resolve to an on-disk path.

Frame walkers such as python-dotenv's find_dotenv() walk sys._getframe()
skipping frames whose co_filename does not exist on disk (like CPython's
'<frozen importlib._bootstrap>').  apython's importlib bridge frames must
likewise report a synthetic '<frozen ...>' co_filename rather than an
on-disk path under lib/.
"""

import os
import sys
import tempfile
import zipfile

with tempfile.TemporaryDirectory() as tmp:
    zpath = os.path.join(tmp, "modpkg.zip")
    with zipfile.ZipFile(zpath, "w") as zf:
        zf.writestr(
            "zipprobe.py",
            (
                "import os, sys\n"
                "f = sys._getframe()\n"
                "existing = []\n"
                "while f is not None:\n"
                "    fn = f.f_code.co_filename\n"
                "    if os.path.exists(fn):\n"
                "        existing.append(os.path.basename(fn))\n"
                "    f = f.f_back\n"
            ),
        )
    sys.path.insert(0, zpath)
    try:
        import zipprobe
    finally:
        sys.path.remove(zpath)
        sys.modules.pop("zipprobe", None)

print("existing:", zipprobe.existing)
