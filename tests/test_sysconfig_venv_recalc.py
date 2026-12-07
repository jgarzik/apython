"""Regression test for sysconfig.get_config_vars() recalculating 'base' and
'platbase' after site.main() activates a virtual environment.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import venv


def test_sysconfig_recalculates_after_site_main():
    d = tempfile.mkdtemp()
    try:
        venv.create(d, with_pip=False)
        py = os.path.join(d, "bin", "python")
        script = (
            "import sysconfig, site, json\n"
            "before = dict(sysconfig.get_config_vars())\n"
            "site.main()\n"
            "after = dict(sysconfig.get_config_vars())\n"
            "print(json.dumps({'before': before['base'], 'after': after['base']}))\n"
        )
        proc = subprocess.run([py, "-S", "-c", script], capture_output=True, text=True)
        assert proc.returncode == 0, f"rc={proc.returncode} err={proc.stderr!r}"
        res = json.loads(proc.stdout)
        assert res["before"] != res["after"], f"base did not recalculate: {res}"
        assert os.path.realpath(res["after"]) == os.path.realpath(d), (
            f"expected {d!r}, got {res['after']!r}"
        )
    finally:
        shutil.rmtree(d, ignore_errors=True)


if __name__ == "__main__":
    test_sysconfig_recalculates_after_site_main()
    print("PASS test_sysconfig_recalculates_after_site_main")
