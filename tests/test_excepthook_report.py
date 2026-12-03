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


# A syntax error's header is read from its attributes (parse_syntax_error).
# When lineno is not an int that parse fails and the error prints as any
# other exception, str() and all; when it succeeds the message line is the
# bare msg.  A filename of None is "<string>".
e = SyntaxError("bad syntax")
show("no lineno, no filename", e)
e.lineno = 100
show("lineno, no filename", e)
e = SyntaxError("bad syntax")
e.filename = "myfile.py"
show("filename, no lineno", e)
e.lineno = 100
show("filename and lineno", e)
e.msg = None
show("msg is None", e)

# print_error_text: the offset is 1-based, leading blanks come off the text
# and the offset with them, a caret left of the text is not printed, and one
# past the end is clipped to it.
for offset in range(-5, 10):
    for add in (0, 2):
        text = " " * add + "text%d" % offset
        show("offset %d, indent %d" % (offset, add),
             SyntaxError("msg", ("file.py", 1, offset + add, text)))

# end_offset sets how many carets, and an end on a later line runs the
# carets to the end of this one.
show("end_offset", SyntaxError("m", ("f.py", 3, 2, "abcdefgh\n", 3, 6)))
show("end on a later line", SyntaxError("m", ("f.py", 3, 2, "abcdefgh\n", 4, 2)))
show("end past the text", SyntaxError("m", ("f.py", 3, 2, "abc", 3, 40)))
# A text with embedded newlines prints from the line the offset is on.
show("embedded newlines", SyntaxError("m", ("f.py", 1, 7, "ab\ncd\nef\n")))
show("tabs and form feeds", SyntaxError("m", ("f.py", 1, 4, "\t\f x = 1")))
show("no text", SyntaxError("m", ("f.py", 1, 4, None)))
show("offset None", SyntaxError("m", ("f.py", 1, None, "x = 1")))


class SubSyntax(SyntaxError):
    pass


show("a subclass", SubSyntax("sub", ("f.py", 2, 1, "y\n")))


# Caret rows are measured in display columns: an East Asian wide or
# fullwidth character takes two (tb_displayline converts every offset with
# _PyPegen_calculate_display_width, which asks unicodedata.east_asian_width).
def caught(fn, *args):
    try:
        fn(*args)
    except BaseException as e:
        return e
    raise AssertionError("no exception")


def wide_call():
    return "✨🐍" + func_说明说明("📗🚛",
        "📗🚛") + "🐍"


def wide_subscript(my_dct):
    return my_dct["✨🚛✨"]["说明"]["🐍"]["说明"]["🐍🐍"]


def wide_binop():
    return "ｗｗｗ" + ｂａｄ * 2


def wide_multiline():
    print(1, ｗｗｗ(
        2, 3))


def wide_left_of_operator(ä, b):
    return ä / b


def narrow_accent(é):
    return é["x"]


show("wide call", caught(wide_call))
show("wide subscript", caught(wide_subscript,
                              {"✨🚛✨": {"说明": {"🐍": {"说明": {"🐍": 1}}}}}))
show("wide binop", caught(wide_binop))
show("wide multiline", caught(wide_multiline))
show("non-ASCII left operand", caught(wide_left_of_operator, 1, 0))
show("narrow accented name", caught(narrow_accent, {}))

# A traceback whose instruction is the frame's first (lasti 0, the RESUME
# on the def line) has a location with zero-width columns: CPython prints
# an empty caret row rather than none (GH-93249).
import types


def first_line():
    return sys._getframe()


frame = first_line()
tb = types.TracebackType(None, frame, 0, first_line.__code__.co_firstlineno)
ki = KeyboardInterrupt()
ki.__traceback__ = tb
show("first line of a frame", ki)


# The same from an indented def, where the row has no columns to pad: the
# row is still written, empty.
class Holder:
    def first_line(self):
        return sys._getframe()


frame = Holder().first_line()
tb = types.TracebackType(None, frame, 0,
                         Holder.first_line.__code__.co_firstlineno)
ki = KeyboardInterrupt()
ki.__traceback__ = tb
show("first line of an indented frame", ki)


# The source line is decoded with the file's PEP 263 coding cookie, which
# is a "coding[:=]name" in a comment on line 1, or on line 2 when line 1 is
# only a comment or blank (Issue3975, Issue18960).
import os
import tempfile


def encoded_case(title, header, text, charset):
    d = tempfile.mkdtemp()
    path = os.path.join(d, "enc.py")
    src = header + "def boom():\n    raise RuntimeError('" + text + "')\n"
    with open(path, "w", encoding=charset) as f:
        f.write(src)
    try:
        with open(path, "rb") as f:
            code = compile(f.read(), path, "exec")
        ns = {}
        exec(code, ns)
        _, text_out = report(caught(ns["boom"]))
    finally:
        os.unlink(path)
        os.rmdir(d)
    print(f"=== {title} ===")
    print(text_out.replace(path, "ENC").replace(HERE, "HERE"), end="")


for charset, text in (("ascii", "foo"), ("iso-8859-1", "h\xe9 ho"),
                      ("utf-8", "h\xe9 ho"), ("GBK", "丂儀")):
    encoded_case(charset + " on line 1", "# coding: %s\n" % charset,
                 text, charset)
    encoded_case(charset + " after a shebang",
                 "#!shebang\n# coding: %s\n" % charset, text, charset)
    encoded_case(charset + " after a blank line",
                 " \t\f\n# coding: %s\n" % charset, text, charset)
encoded_case("cookie after code is ignored", "x=0\n# coding: GBK\n",
             "h\xe9 ho", "utf-8")
encoded_case("latin-1 spelled with underscores", "# -*- coding: latin_1 -*-\n",
             "caf\xe9", "latin-1")
