# What sys.__excepthook__ writes, compared line for line with CPython's C
# printer (PyErr_Display).  _testcapi.exception_print and every uncaught
# exception go through the same native report, so this is the report a
# user sees.
#
# Each report is captured through sys.stderr and printed with this file's
# own path replaced, so the comparison does not depend on how either
# interpreter spells the path of the script it is running.

import io
import sys


def report(exc, tb=None):
    """Run the hook on exc, with its own traceback unless tb is given."""
    buf = io.StringIO()
    old = sys.stderr
    sys.stderr = buf
    try:
        result = sys.__excepthook__(
            type(exc), exc, exc.__traceback__ if tb is None else tb)
    finally:
        sys.stderr = old
    return result, buf.getvalue()


HERE = report.__code__.co_filename


def show(title, exc, tb=None):
    result, text = report(exc, tb)
    print(f"=== {title} ===")
    print(text.replace(HERE, "HERE"), end="")
    if result is not None:
        print("returned", repr(result))


# A traceback handed to the hook is put on an exception that has none
# (bpo-18776); without it the report has no traceback at all.
try:
    1 / 0
except ZeroDivisionError as z:
    detached_tb = z.__traceback__
fresh = ValueError("detached")
show("explicit traceback on a bare exception", fresh, detached_tb)
print("attached:", fresh.__traceback__ is detached_tb)

# One that already has a traceback keeps it.
try:
    raise KeyError("own")
except KeyError as k:
    own = k
show("own traceback wins", own, detached_tb)

# sys.stderr = None: nothing is printed and the hook still returns None.
old = sys.stderr
sys.stderr = None
try:
    print("stderr None returns:", sys.__excepthook__(
        ValueError, ValueError("ignored"), None))
finally:
    sys.stderr = old


# The message line: module.qualname, then ": str(exc)" unless that is empty.
# A __module__ that is not a str is "<unknown>." (print_exception_message),
# and a __str__ that raises is reported in place of the text.
class NotUnicode(Exception):
    def __str__(self):
        return "I am X"


NotUnicode.__module__ = 42
show("__module__ is not a str", NotUnicode())
NotUnicode.__module__ = None
show("__module__ is None", NotUnicode())


class BadStr(Exception):
    def __str__(self):
        1 / 0


show("__str__ raises", BadStr())
print("still nothing pending:", sys.exc_info())


class EmptyStr(Exception):
    def __str__(self):
        return ""


show("__str__ is empty", EmptyStr())


class Plain(Exception):
    pass


Plain.__module__ = "some.where"
show("dotted __module__", Plain("x"))
