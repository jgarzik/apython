"""Interactive startup using the standard-library console."""

import code
import os
import sys


class Console(code.InteractiveConsole):
    def raw_input(self, prompt=""):
        if "readline" in sys.modules:
            try:
                if sys.stdin.isatty() and sys.stdout.isatty():
                    return input(prompt)
            except (ValueError, OSError, AttributeError):
                pass
        sys.stdout.flush()
        sys.stderr.write(prompt)
        sys.stderr.flush()
        try:
            line = sys.stdin.readline()
        except (ValueError, OSError):
            raise EOFError
        if line == "":
            raise EOFError
        return line.removesuffix("\n")


def _run_startup(namespace):
    if sys.flags.ignore_environment:
        return
    try:
        is_tty = sys.stdin.isatty()
    except Exception:
        is_tty = False
    if not is_tty:
        return
    filename = os.environ.get("PYTHONSTARTUP")
    if not filename or not os.path.isfile(filename):
        return
    try:
        sys.audit("cpython.run_startup", filename)
        with open(filename, "rb") as f:
            source = f.read()
        exec(compile(source, filename, "exec"), namespace)
    except SystemExit:
        raise
    except BaseException:
        sys.excepthook(*sys.exc_info())


def interact(namespace, startup=True):
    if startup:
        _run_startup(namespace)
    hook = getattr(sys, "__interactivehook__", None)
    if hook is not None:
        try:
            sys.audit("cpython.run_interactivehook", hook)
            hook()
        except Exception:
            sys.stderr.write("Failed calling sys.__interactivehook__\n")
            sys.excepthook(*sys.exc_info())
    sys.audit("cpython.run_stdin")
    if startup and not sys.flags.quiet:
        banner = "Python " + sys.version + " on " + sys.platform
    else:
        banner = ""
    Console(namespace, filename="<stdin>").interact(banner=banner, exitmsg="")
