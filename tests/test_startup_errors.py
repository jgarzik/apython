# A program that does not compile, read from a file, from standard input and
# from -c: site has run by then, so its sys.excepthook gets the error.

import os
import subprocess
import sys
import tempfile

HOOK = """
import codecs, sys
def hook(t, e, tb):
    print(t.__name__, e, getattr(e, "offset", None), getattr(e, "end_lineno", None),
          getattr(e, "end_offset", None), repr(getattr(e, "text", None)))
sys.excepthook = hook
codecs.register(lambda n: codecs.lookup("latin-1") if n == "mylat" else None)
print("site")
"""

SOURCES = (
    "\\", " \\", "a\\", "a\\\n", "x=1\n\\", "if 1:\n \\", "(\\", 'a = "\\', "  a \\",
    "if 1:\n \\\n \\", "\\\n", "(\n", "x = [1,\n2", "x = = 1",
    "x = = 1\ny = 2\n", "if 1:\npass\n", "if 1:\n", "if 1:\n\n\n", "def f():\n # c\n",
    "try:\n pass", 'x = """\na\n', 'x = "a\n', ")\n", "class A:\n x=1\n  y=2\n",
    "x = 1 +\n", "@a", "return\n", "1 = 2\n", "a b", "1/0\n", "# coding: mylat\nx = '\xe9'\n1/0",
    "x = '\xe9'", "#\n#\xe9\n", "# coding: utf-8\nx = '\xe9'", "# coding: ascii\n# \xe9\n",
    "# coding: nosuch\n", "# coding: rot13\n", "# coding: utf-16\npass\n", "\xef\xbb\xbfprint(2)\n",
    "\xef\xbb\xbf# coding: latin-1\n", "print(1)\n\0\n", "print(1)\0\n",
    "# coding: shift_jis\nprint(ascii('\x82\xa0'))\n", "#\n# coding: latin-1\nprint(ascii('\xe9'))\n")


def run(args, **kw):
    r = subprocess.run([sys.executable, *args], capture_output=True, **kw)
    text = (r.stdout + r.stderr).decode()
    return r.returncode, text.replace(tmp, "TMP").replace(sys.executable, "PYTHON")


with tempfile.TemporaryDirectory() as tmp:
    with open(os.path.join(tmp, "sitecustomize.py"), "w") as f:
        f.write(HOOK)
    env = dict(os.environ, PYTHONPATH=tmp)
    name = os.path.join(tmp, "prog.py")
    for source in SOURCES:
        with open(name, "w", encoding="latin-1") as f:
            f.write(source)
        print(repr(source))
        print(" file ", *run([name], env=env))
        with open(name) as f:
            print(" stdin", *run(["-"], env=env, stdin=f))
        if source.isascii() and "\0" not in source:
            print(" -c   ", *run(["-c", source], env=env))
    with open(name, "w") as f:
        f.write("\\")
    print(*run([name]))
    print(*run([os.path.join(tmp, "absent.py")], env=env))
    print(*run(["-c", b"\xff"]))
    print(*run([name, "x"], env=dict(env, PYTHONINSPECT="1"), stdin=subprocess.DEVNULL))

    # The interactive interpreter, when its input ends inside a statement.
    for source in "(\n", "x = (\n1\n", "if 1:\n  print(3)\n", "print(1)\n  2\n", 'x = """a\n':
        r = subprocess.run([sys.executable, "-i", "-q"], input=source,
                           capture_output=True, text=True)
        print(repr(source), r.returncode, r.stdout, r.stderr)
