# Reassigning sys.path in sitecustomize.py (as pip's isolated build env does)
# must not leave sys_path_add_script_dir or import with a dangling pointer, and
# path0 must be inserted at index 0 of the live sys.path list rather than
# overwriting sys.path[0].
import os
import subprocess
import sys
import tempfile

with tempfile.TemporaryDirectory() as tmp:
    def run_case(label, site_code, cmd_args):
        case_dir = os.path.join(tmp, label)
        os.makedirs(case_dir, exist_ok=True)
        with open(os.path.join(case_dir, "sitecustomize.py"), "w") as f:
            f.write(site_code)
        env = os.environ.copy()
        env["PYTHONPATH"] = case_dir
        env["PYTHONNOUSERSITE"] = "1"
        r = subprocess.run(
            [sys.executable] + cmd_args,
            env=env,
            capture_output=True,
            text=True,
        )
        print(label, r.returncode, r.stdout.strip(), repr(r.stderr.strip()))

    # 1. Exact pip isolated build env pattern: copy + reassign sys.path, then import json
    run_case(
        "pip_sitecustomize",
        (
            "import os, site, sys\n"
            "original_sys_path = sys.path[:]\n"
            "known_paths = set()\n"
            "site.addsitedir('/tmp', known_paths=known_paths)\n"
            "sys.path = original_sys_path\n"
        ),
        ["-c", "import json, sys; print(json.dumps([sys.path[0], len(sys.path) > 1]))"],
    )

    # 2. Custom sys.path under -c: '' must be inserted before custom entries
    run_case(
        "custom_dash_c",
        "import sys\nsys.path = ['/custom_a', '/custom_b']\n",
        ["-c", "import sys; print(sys.path)"],
    )

    # 3. Custom sys.path under script file: script dir inserted before custom entries
    script = os.path.join(tmp, "run_script.py")
    with open(script, "w") as f:
        f.write(
            "import os, sys; "
            "print(sys.path[0] == os.path.dirname(os.path.abspath(__file__)), sys.path[1:])\n"
        )
    run_case(
        "custom_script",
        "import sys\nsys.path = ['/custom_a', '/custom_b']\n",
        [script],
    )

    # 4. Empty sys.path from sitecustomize.py
    run_case(
        "empty_sys_path",
        "import sys\nsys.path = []\n",
        ["-c", "import sys; print(sys.path)"],
    )
