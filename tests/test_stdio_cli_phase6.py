"""Differential test for Phase 6: real stdio streams and CLI/env flags."""

import io
import os
import subprocess
import sys
import tempfile

PY = sys.executable


def run_py(*args, env=None, input=None, pass_fds=()):
    full_env = dict(os.environ)
    if env:
        for k, v in env.items():
            if v is None:
                full_env.pop(k, None)
            else:
                full_env[k] = v
    return subprocess.run(
        [PY, *args],
        env=full_env,
        input=input,
        capture_output=True,
        pass_fds=pass_fds,
    )


# 1. Real _io.TextIOWrapper standard streams
assert isinstance(sys.stdin, io.TextIOWrapper), type(sys.stdin)
assert isinstance(sys.stdout, io.TextIOWrapper), type(sys.stdout)
assert isinstance(sys.stderr, io.TextIOWrapper), type(sys.stderr)
assert sys.stdin is sys.__stdin__
assert sys.stdout is sys.__stdout__
assert sys.stderr is sys.__stderr__
assert hasattr(sys.stdout, "reconfigure")
assert hasattr(sys.stdin, "readlines")
assert sys.stderr.errors == "backslashreplace", sys.stderr.errors
assert sys.stdout.mode == "w"
assert sys.stderr.mode == "w"
assert sys.stdin.mode == "r"
assert sys.stdout.name == "<stdout>"
assert sys.stderr.name == "<stderr>"
assert sys.stdin.name == "<stdin>"
print("stdio_types_ok")

# 2. reconfigure() and readlines()
r = run_py("-c", """
import sys
sys.stdout.reconfigure(errors='replace', line_buffering=True)
print(sys.stdout.errors, sys.stdout.line_buffering)
lines = sys.stdin.readlines()
print(lines)
""", input=b"a\nb\n")
assert r.returncode == 0, r.stderr
assert r.stdout.decode().splitlines() == ["replace True", "['a\\n', 'b\\n']"], r.stdout
print("reconfigure_readlines_ok")

# 3. Non-interactive buffering & -u / PYTHONUNBUFFERED
r = run_py("-c", """
import sys
o, e = sys.stdout, sys.stderr
print(o.isatty(), o.write_through, o.line_buffering)
print(e.isatty(), e.write_through, e.line_buffering)
""")
assert r.returncode == 0, r.stderr
assert r.stdout.decode().splitlines() == ["False False False", "False False True"], r.stdout

for flag_args, env_arg in [(("-u",), None), ((), {"PYTHONUNBUFFERED": "1"})]:
    r = run_py(*flag_args, "-c",
               "import os, sys; sys.stdout.write('hi'); os._exit(0)",
               env=env_arg)
    assert r.returncode == 0 and r.stdout == b"hi", (flag_args, env_arg, r.stdout, r.stderr)
    r = run_py(*flag_args, "-c",
               "import os, sys; sys.stdout.buffer.write(b'bi'); os._exit(0)",
               env=env_arg)
    assert r.returncode == 0 and r.stdout == b"bi", (flag_args, env_arg, r.stdout, r.stderr)
print("unbuffered_ok")

# 4. PYTHONIOENCODING
r = run_py("-c", "import sys; print(sys.stdout.encoding.lower(), sys.stdout.errors, sys.stderr.errors)",
           env={"PYTHONIOENCODING": "ascii:replace"})
assert r.returncode == 0, r.stderr
assert r.stdout.decode().strip() == "ascii replace backslashreplace", r.stdout
print("ioencoding_ok")

# 5. Closed standard file descriptors -> None
code_closed = (
    "import os, sys\n"
    "assert sys.stdin is None, sys.stdin\n"
    "os._exit(42)\n"
)
p = subprocess.Popen(
    [PY, "-c", code_closed],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    preexec_fn=lambda: os.close(0),
)
_, err = p.communicate()
assert p.returncode == 42, (p.returncode, err)
print("closed_fd_ok")

# 6. -O / -OO / PYTHONOPTIMIZE
r = run_py("-O", "-c", "import sys; assert False; print(sys.flags.optimize, __debug__)")
assert r.returncode == 0 and r.stdout.decode().strip() == "1 False", (r.returncode, r.stdout, r.stderr)

r = run_py("-OO", "-c", '''"moddoc"
import sys
def f():
    "fdoc"
class C:
    "cdoc"
print(sys.flags.optimize, __debug__, __doc__, f.__doc__, C.__doc__)
''')
assert r.returncode == 0 and r.stdout.decode().strip() == "2 False None None None", (r.returncode, r.stdout, r.stderr)

r = run_py("-c", "import sys; assert False; print(sys.flags.optimize, __debug__)",
           env={"PYTHONOPTIMIZE": "1"})
assert r.returncode == 0 and r.stdout.decode().strip() == "1 False", (r.returncode, r.stdout, r.stderr)
print("optimize_ok")

# 7. -X int_max_str_digits / PYTHONINTMAXSTRDIGITS
r = run_py("-X", "int_max_str_digits=0", "-c",
           "import sys; print(sys.flags.int_max_str_digits, sys.get_int_max_str_digits())")
assert r.returncode == 0 and r.stdout.decode().strip() == "0 0", (r.returncode, r.stdout, r.stderr)

r = run_py("-c", "import sys; print(sys.flags.int_max_str_digits, sys.get_int_max_str_digits())",
           env={"PYTHONINTMAXSTRDIGITS": "2000"})
assert r.returncode == 0 and r.stdout.decode().strip() == "2000 2000", (r.returncode, r.stdout, r.stderr)

for bad_args, bad_env in [
    (("-X", "int_max_str_digits=100"), None),
    (("-X", "int_max_str_digits=foo"), None),
    (("-X", "int_max_str_digits"), None),
    ((), {"PYTHONINTMAXSTRDIGITS": "100"}),
    ((), {"PYTHONINTMAXSTRDIGITS": "foo"}),
]:
    r = run_py(*bad_args, "-c", "pass", env=bad_env)
    assert r.returncode != 0, (bad_args, bad_env, r.returncode)
print("int_max_str_digits_ok")

# 8. Hash randomization (-R, PYTHONHASHSEED, -E)
hashes = set()
for _ in range(4):
    r = run_py("-c", "import sys; print(sys.flags.hash_randomization, hash('spam'))",
               env={"PYTHONHASHSEED": None})
    assert r.returncode == 0, r.stderr
    parts = r.stdout.decode().split()
    assert parts[0] == "1", parts
    hashes.add(parts[1])
assert len(hashes) > 1, hashes

r1 = run_py("-c", "import sys; print(sys.flags.hash_randomization, hash('spam'))",
            env={"PYTHONHASHSEED": "0"})
r2 = run_py("-c", "import sys; print(sys.flags.hash_randomization, hash('spam'))",
            env={"PYTHONHASHSEED": "0"})
assert r1.returncode == 0 and r1.stdout == r2.stdout
assert r1.stdout.decode().startswith("0 "), r1.stdout

r3 = run_py("-c", "import sys; print(sys.flags.hash_randomization, hash('spam'))",
            env={"PYTHONHASHSEED": "12345"})
r4 = run_py("-c", "import sys; print(sys.flags.hash_randomization, hash('spam'))",
            env={"PYTHONHASHSEED": "12345"})
assert r3.returncode == 0 and r3.stdout == r4.stdout
assert r3.stdout.decode().startswith("1 "), r3.stdout

r5 = run_py("-E", "-c", "import sys; print(sys.flags.hash_randomization)",
            env={"PYTHONHASHSEED": "0"})
assert r5.returncode == 0 and r5.stdout.decode().strip() == "1", r5.stdout
print("hash_randomization_ok")

# 9. PYTHONUTF8 and LC_ALL=C
r = run_py("-c", "import sys; print(sys.flags.utf8_mode)",
           env={"PYTHONUTF8": "1"})
assert r.returncode == 0 and r.stdout.decode().strip() == "1", r.stdout

r = run_py("-X", "utf8=0", "-c", "import sys; print(sys.flags.utf8_mode)",
           env={"PYTHONUTF8": "1"})
assert r.returncode == 0 and r.stdout.decode().strip() == "0", r.stdout

r = run_py("-c", "import sys; print(sys.flags.utf8_mode)",
           env={"LC_ALL": "C", "PYTHONUTF8": None})
assert r.returncode == 0 and r.stdout.decode().strip() == "1", r.stdout
print("utf8_mode_ok")

# 10. SystemExit with non-str object, __cached__, and -m argv[0]
r = run_py("-c", "import sys; sys.exit(Exception('some text'))")
assert r.returncode == 1 and r.stderr.decode().strip() == "some text", (r.returncode, r.stderr)

r = run_py("-c", "assert '__cached__' not in globals()")
assert r.returncode == 0, r.stderr

with tempfile.TemporaryDirectory() as td:
    script = os.path.join(td, "chk_cached.py")
    with open(script, "w") as f:
        f.write("assert '__cached__' in globals() and __cached__ is None\nprint('cached_ok')\n")
    r = run_py(script)
    assert r.returncode == 0 and r.stdout.decode().strip() == "cached_ok", (r.returncode, r.stdout, r.stderr)

    pkg = os.path.join(td, "mypkg")
    os.mkdir(pkg)
    with open(os.path.join(pkg, "__init__.py"), "w") as f:
        f.write("import sys; print('init_argv0', sys.argv[0])\n")
    with open(os.path.join(pkg, "sub.py"), "w") as f:
        f.write("import sys; print('sub_argv0', os.path.basename(sys.argv[0]))\n" if False else "print('sub_ok')\n")
    r = run_py("-m", "mypkg.sub", env={"PYTHONPATH": td})
    assert r.returncode == 0, r.stderr
    assert r.stdout.decode().splitlines() == ["init_argv0 -m", "sub_ok"], r.stdout
print("misc_cli_ok")

# 11. Daemon thread holding stdout lock at shutdown must not deadlock
r = subprocess.run(
    [PY, "-I", "-c", """
import os, sys, threading, time
r_fd, w_fd = os.pipe()
os.dup2(w_fd, 1)
os.close(w_fd)
def f():
    while True:
        sys.stdout.write("x" * 100000)
        sys.stdout.flush()
t = threading.Thread(target=f, daemon=True)
t.start()
time.sleep(0.15)
"""],
    capture_output=True,
    timeout=30,
)
assert r.returncode != 0, (r.returncode, r.stderr)
assert b"Fatal Python error: _enter_buffered_busy" in r.stderr, r.stderr
print("shutdown_daemon_no_deadlock_ok")
print("ALL_OK")
