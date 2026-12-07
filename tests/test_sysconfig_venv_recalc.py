"""Regression test for sysconfig.get_config_vars() recalculating 'base' and
'platbase' after site.main() activates a virtual environment.
"""
import importlib
import json
import os
import shutil
import subprocess
import sys
import sysconfig
import tempfile
import venv


def test_sysconfig_recalculates_after_site_main():
    # Runtime prefix keys must not be hardcoded in _sysconfigdata so
    # sysconfig.get_config_vars() recalculates them when sys.prefix changes.
    mod = importlib.import_module(sysconfig._get_sysconfigdata_name())
    for key in ("base", "platbase", "installed_base", "installed_platbase", "userbase"):
        assert key not in mod.build_time_vars, f"unexpected runtime key {key!r} in build_time_vars"

    d = tempfile.mkdtemp()
    try:
        venv.create(d, with_pip=False)
        py = os.path.join(d, "bin", "python")
        script = (
            "import sys, sysconfig, site, json\n"
            "before = dict(sysconfig.get_config_vars())\n"
            "site.main()\n"
            "after = dict(sysconfig.get_config_vars())\n"
            "print(json.dumps({'before': before['base'], 'after': after['base'], 'prefix': sys.prefix}))\n"
        )
        proc = subprocess.run([py, "-S", "-c", script], capture_output=True, text=True)
        assert proc.returncode == 0, f"rc={proc.returncode} err={proc.stderr!r}"
        res = json.loads(proc.stdout)
        assert os.path.realpath(res["prefix"]) == os.path.realpath(d)
        # Debian-patched system python3 overrides sysconfig base to '/usr';
        # verify exact recalculation on upstream CPython 3.12.9+ and apython.
        if sys.version_info >= (3, 12, 9):
            assert res["before"] != res["after"], f"base did not recalculate: {res}"
            assert os.path.realpath(res["after"]) == os.path.realpath(d), (
                f"expected {d!r}, got {res['after']!r}"
            )
    finally:
        shutil.rmtree(d, ignore_errors=True)


if __name__ == "__main__":
    test_sysconfig_recalculates_after_site_main()
    print("PASS test_sysconfig_recalculates_after_site_main")
