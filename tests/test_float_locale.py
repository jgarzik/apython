"""LC_NUMERIC's decimal point is not one Python's floats are written with."""
import locale
import os
import shutil
import subprocess
import sys
import tempfile

BODY = r"""
import json, locale, marshal, pickle
locale.setlocale(locale.LC_NUMERIC, "de_DE.UTF-8")
print(locale.localeconv()["decimal_point"])
print(float("1.5"), float(" 1_0.5e3 "), float(b"2.5"), complex("1.5+2.5j"))
print("%.3f %g %e %r %s" % (1.5, 1.5, 1.5, 1.5, 1.5))
print(f"{1234.5:.17g} {1.5:,} {1e300:.2f}"[:60], format(1234.5, "n"), format(1.5, "n"))
print(eval("1.5"), eval("2.5j"), eval("1234567890.12345678901234567890"))
print(json.loads("[1.5, 0.12345678901234567890123]"), json.dumps(1.5))
print(round(1.25, 1), round(2.675, 2), round(5.5e22, -22), str(1.5 + 2j))
print(pickle.loads(pickle.dumps(1.5, 0)), float.fromhex("0x1.8p0"), (1.5).hex())
print(locale.str(1.5), locale.atof("1,5"))
try:
    float("1,5")
except ValueError as e:
    print(e)
"""

# The locale is made here, where there is something to make it with.
with tempfile.TemporaryDirectory() as d:
    localedef = shutil.which("localedef")
    made = localedef and subprocess.run(
        [localedef, "-i", "de_DE", "-f", "UTF-8", os.path.join(d, "de_DE.UTF-8")],
        capture_output=True).returncode < 4 and os.listdir(d)
    if made:
        r = subprocess.run([sys.executable, "-c", BODY], capture_output=True, text=True,
                           env={**os.environ, "LOCPATH": d})
        print(r.stdout, r.stderr)
    else:
        print("no comma to be had")
