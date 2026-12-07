"""Regression tests for CLI/fs surrogateescape, UTF-8 mode, C.UTF-8 stdio
surrogateescape, and -X dev eager codec/error validation.
"""
import os
import subprocess
import sys
import tempfile


def test_getcwd_surrogateescape():
    base = tempfile.mkdtemp()
    old_cwd = os.getcwd()
    try:
        raw_dir = os.path.join(os.fsencode(base), b"sub-\xff.dir")
        os.mkdir(raw_dir)
        os.chdir(raw_dir)
        cwd = os.getcwd()
        assert os.path.basename(cwd) == "sub-\udcff.dir", f"got {cwd!r}"
        assert [ord(c) for c in os.path.basename(cwd)][4] == 0xDCFF
    finally:
        os.chdir(old_cwd)
        if os.path.exists(raw_dir):
            os.rmdir(raw_dir)
        os.rmdir(base)


def test_argv_invalid_utf8_surrogateescape():
    raw = b"\xff\xc3\xff\xc3\xa9\xed\xa0\x80\xfd\xbf\xbf\xbb\xba\xba"
    code = "import os, sys; print(ascii(os.fsencode(sys.argv[1])))"
    for extra_args, env_upd in [
        ([], {}),
        (["-X", "utf8=1"], {}),
        ([], {"LC_ALL": "C"}),
    ]:
        env = os.environ.copy()
        env.update(env_upd)
        proc = subprocess.run(
            [os.fsencode(sys.executable), *(a.encode() for a in extra_args), b"-c", code.encode(), raw],
            capture_output=True,
            env=env,
        )
        assert proc.returncode == 0, f"rc={proc.returncode} err={proc.stderr!r}"
        assert proc.stdout.decode("ascii").strip() == ascii(raw), (
            f"extra={extra_args} env={env_upd} got={proc.stdout!r} want={ascii(raw)!r}"
        )


def test_utf8_mode_zero_c_locale_argv():
    raw = "h\xe9\u20ac".encode("utf-8")
    env = os.environ.copy()
    env["LC_ALL"] = "C"
    proc = subprocess.run(
        [
            os.fsencode(sys.executable),
            b"-X",
            b"utf8=0",
            b"-c",
            b"import sys; print(sys.getfilesystemencoding(), ascii(sys.argv[1]))",
            raw,
        ],
        capture_output=True,
        env=env,
    )
    assert proc.returncode == 0, f"rc={proc.returncode} err={proc.stderr!r}"
    out = proc.stdout.decode("ascii").strip()
    expected = "ascii " + ascii("h\udcc3\udca9\udce2\udc82\udcac")
    assert out == expected, f"got {out!r}, expected {expected!r}"


def test_c_utf8_locale_stdio_surrogateescape():
    env = os.environ.copy()
    for k in ("LANG", "LC_ALL", "LC_CTYPE", "PYTHONIOENCODING", "PYTHONCOERCECLOCALE"):
        env.pop(k, None)
    env["LC_CTYPE"] = "C.UTF-8"
    proc = subprocess.run(
        [
            sys.executable,
            "-X",
            "utf8=0",
            "-c",
            "import sys; print(sys.stdin.encoding, sys.stdin.errors, sys.stdout.errors)",
        ],
        capture_output=True,
        text=True,
        env=env,
    )
    assert proc.returncode == 0, f"rc={proc.returncode} err={proc.stderr!r}"
    assert proc.stdout.strip() == "utf-8 surrogateescape surrogateescape", (
        f"got {proc.stdout!r}"
    )


def test_dev_mode_encoding_errors_validation():
    code = """
bad = 'Boom, Shaka Laka, Boom!'
for fn in (
    lambda: str(b'', encoding=bad),
    lambda: str(b'', errors=bad),
    lambda: str(b'short', 'utf8', errors=bad),
    lambda: bytes('', encoding=bad),
    lambda: bytes('', 'utf8', errors=bad),
    lambda: bytearray('', 'utf8', errors=bad),
    lambda: b''.decode(encoding=bad),
    lambda: b''.decode('utf8', errors=bad),
    lambda: ''.encode(encoding=bad),
    lambda: ''.encode('utf8', errors=bad),
):
    try:
        fn()
    except LookupError:
        pass
    else:
        raise AssertionError("did not raise LookupError")
print("OK")
"""
    proc = subprocess.run(
        [sys.executable, "-X", "dev", "-c", code],
        capture_output=True,
        text=True,
    )
    assert proc.returncode == 0 and proc.stdout.strip() == "OK", (
        f"rc={proc.returncode} out={proc.stdout!r} err={proc.stderr!r}"
    )
    assert b"".decode("nope") == ""


if __name__ == "__main__":
    for fn in (
        test_getcwd_surrogateescape,
        test_argv_invalid_utf8_surrogateescape,
        test_utf8_mode_zero_c_locale_argv,
        test_c_utf8_locale_stdio_surrogateescape,
        test_dev_mode_encoding_errors_validation,
    ):
        fn()
        print(f"PASS {fn.__name__}")
