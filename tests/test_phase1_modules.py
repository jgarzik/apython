import _crypt
import curses
import curses.ascii
import curses.panel
import curses.textpad
import fcntl
import locale
import os
import select
import struct
import subprocess
import symtable
import sys
import termios
import time
import warnings
from unittest.mock import MagicMock

warnings.filterwarnings("ignore", category=DeprecationWarning)
import spwd

# 1. _locale completion
cs = locale.nl_langinfo(locale.CODESET)
assert isinstance(cs, str) and len(cs) > 0
assert isinstance(locale.getencoding(), str)
assert locale.strcoll("a", "b") < 0
assert locale.strcoll("b", "b") == 0
assert locale.strcoll("c", "b") > 0
assert locale.strxfrm("abc") < locale.strxfrm("abd")
assert locale.gettext("hello") == "hello"
assert locale.dgettext("messages", "hello") == "hello"

# 2. _crypt
h_des = _crypt.crypt("secret", "ab")
assert h_des == "abNANd1rDfiNc", h_des
h_sha256 = _crypt.crypt("secret", "$5$testsalt$")
assert h_sha256.startswith("$5$testsalt$"), h_sha256
h_sha512 = _crypt.crypt("secret", "$6$testsalt$")
assert h_sha512.startswith("$6$testsalt$"), h_sha512

# 3. spwd
ent9 = spwd.struct_spwd(("alice", "x", 19000, 0, 99999, 7, -1, -1, -1))
assert len(ent9) == 9
assert ent9.sp_namp == "alice" and ent9.sp_nam is None
assert ent9.sp_pwdp == "x" and ent9.sp_pwd is None
assert ent9.sp_lstchg == 19000 and ent9.sp_warn == 7
ent11 = spwd.struct_spwd(("alice", "x", 19000, 0, 99999, 7, -1, -1, -1, "alice", "x"))
assert len(ent11) == 9
assert ent11.sp_namp == "alice" and ent11.sp_nam == "alice"
assert ent11.sp_pwdp == "x" and ent11.sp_pwd == "x"
try:
    spwd.getspnam("__nonexistent_user_apython_test__")
    assert False
except (KeyError, PermissionError):
    pass

# 4. _symtable / symtable (including DEF_ANNOT + PEP 695 + comprehensions)
src = """
x: int = 1
def outer(a):
    y: str
    def inner():
        return a
    return [i for i in range(a)]
class C[T]:
    v: T
"""
st = symtable.symtable(src, "<test>", "exec")
assert st.get_type() == "module"
assert st.lookup("x").is_annotated() is True
assert st.lookup("x").is_assigned() is True
fn_st = [c for c in st.get_children() if c.get_name() == "outer"][0]
assert fn_st.lookup("y").is_annotated() is True
assert fn_st.lookup("y").is_local() is True
assert fn_st.lookup("a").is_parameter() is True
assert "a" in fn_st.get_frees() or fn_st.lookup("a").is_local()
cls_st = [c for c in st.get_children() if c.get_name() == "C"][0]
assert cls_st.get_type() == "type parameter"

try:
    symtable.symtable("def f(x):\n    global x\n", "<bad>", "exec")
    assert False
except SyntaxError:
    pass

# 5. _curses & _curses_panel (non-PTY + PTY)
assert len(curses.ncurses_version) == 3
assert curses.ncurses_version.major >= 5
assert curses.ascii.ctrl("a") == "\x01"
assert curses.ascii.unctrl("\x01") == "^A"

mock_win = MagicMock(spec=curses.window)
mock_win.getyx.return_value = (1, 1)
mock_win.getmaxyx.return_value = (10, 20)
tb = curses.textpad.Textbox(mock_win)
tb.do_command(ord("z"))
mock_win.addch.assert_called_with(ord("z"))

# PTY test for initscr, window ops, color, and panel stack via /dev/ptmx
TIOCSPTLCK = 0x40045431
TIOCGPTN = 0x80045430
master = os.open("/dev/ptmx", os.O_RDWR | os.O_NOCTTY)
fcntl.ioctl(master, TIOCSPTLCK, struct.pack("i", 0))
ptn = struct.unpack("i", fcntl.ioctl(master, TIOCGPTN, struct.pack("i", 0)))[0]
slave = os.open(f"/dev/pts/{ptn}", os.O_RDWR | os.O_NOCTTY)
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
env = os.environ.copy()
env["TERM"] = "xterm-256color"
child_code = """
import gc, curses, curses.panel
s = curses.initscr()
try:
    assert curses.isendwin() is False
    assert curses.LINES == 24 and curses.COLS == 80
    s.addstr(0, 0, "hi")
    w1 = curses.newwin(5, 5, 1, 1)
    w2 = curses.newwin(5, 5, 2, 2)
    p1 = curses.panel.new_panel(w1)
    p2 = curses.panel.new_panel(w2)
    assert curses.panel.top_panel() is p2
    assert curses.panel.bottom_panel() is p1
    p1.set_userptr("tag")
    assert p1.userptr() == "tag"
    p1.set_userptr(None)
    p1.top()
    assert curses.panel.top_panel() is p1
    curses.panel.update_panels()
    del p1, p2, w1, w2
    gc.collect()
    assert curses.panel.top_panel() is None
    print("CURSES_PTY_OK")
finally:
    curses.endwin()
    assert curses.isendwin() is True
"""
proc = subprocess.Popen(
    [sys.executable, "-c", child_code],
    stdin=slave,
    stdout=slave,
    stderr=subprocess.PIPE,
    env=env,
    close_fds=True,
)
os.close(slave)
out, err = b"", b""
t0 = time.monotonic()
while time.monotonic() - t0 < 10:
    rlist = [proc.stderr]
    if proc.poll() is None:
        rlist.append(master)
    r, _, _ = select.select(rlist, [], [], 0.1)
    if master in r:
        try:
            out += os.read(master, 65536)
        except OSError:
            pass
    if proc.stderr in r:
        d = os.read(proc.stderr.fileno(), 65536)
        if not d:
            break
        err += d
    elif proc.poll() is not None:
        err += proc.stderr.read()
        break
else:
    proc.kill()
os.close(master)
proc.wait(timeout=2)
assert proc.returncode == 0 and b"CURSES_PTY_OK" in out, (proc.returncode, err.decode())

print("phase1_modules_ok")
