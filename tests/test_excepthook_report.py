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


# Exception groups (print_exception_group): each nesting level indents two
# columns and draws a "| " margin before every line it owns, numbered
# separators open each sub-exception, at most 15 are shown and 10 levels
# deep, and the last one closes the frame.
def raise_eg(msg, excs):
    raise ExceptionGroup(msg, excs)


def eg_basic():
    raise_eg("eg", [ValueError(1), TypeError(2)])


def eg_nested():
    try:
        raise_eg("inner", [KeyError("k"), ValueError("v")])
    except ExceptionGroup as inner:
        raise_eg("outer", [inner, OSError("o")])


def eg_cause():
    try:
        raise_eg("cause", [ValueError(1)])
    except ExceptionGroup as c:
        raise ExceptionGroup("eg", [TypeError(2)]) from c


def eg_context():
    try:
        raise_eg("ctx", [ValueError(1)])
    except ExceptionGroup:
        raise ExceptionGroup("eg", [TypeError(2)])


def eg_chained_member():
    try:
        1 / 0
    except ZeroDivisionError as z:
        try:
            raise ValueError("member") from z
        except ValueError as v:
            raise_eg("chained", [v])


def eg_wide():
    raise_eg("wide", [ValueError(i) for i in range(1000)])


def eg_sixteen():
    raise_eg("sixteen", [ValueError(i) for i in range(16)])


def eg_deep():
    e = TypeError("bottom")
    for i in range(14):
        e = ExceptionGroup("level %d" % i, [e, ValueError(i)])
    raise e


def eg_notes():
    excs = []
    for i in range(3):
        e = ValueError(i)
        e.add_note("note %d" % i)
        e.add_note("second line\nof note %d" % i)
        excs.append(e)
    eg = ExceptionGroup("noted", excs)
    eg.add_note("group note")
    raise eg


show("group", caught(eg_basic))
show("nested group", caught(eg_nested))
show("group with a cause", caught(eg_cause))
show("group with a context", caught(eg_context))
show("member with its own chain", caught(eg_chained_member))
show("1000 members", caught(eg_wide))
show("16 members", caught(eg_sixteen))
show("14 levels", caught(eg_deep))
show("notes in a group", caught(eg_notes))
bare = BaseExceptionGroup("no traceback", [ValueError("a"), BaseExceptionGroup(
    "inner base", [KeyboardInterrupt()])])
show("group with no traceback", bare)
same = ValueError("twice")
show("one member twice", ExceptionGroup("dup", [same, same]))

# __notes__ as print_exception_notes reads it: a real attribute lookup, a
# non-sequence printed by repr, a str() or repr() that raises reported in
# place, every line of a note under the margin, and an error from looking
# them up reported as a note.
class BadThing:
    def __str__(self):
        return "bad str"

    def __repr__(self):
        return "bad repr"


class Unprintable:
    def __repr__(self):
        raise ValueError("bad value")

    def __str__(self):
        raise ValueError("bad value")


for notes in (BadThing(), Unprintable(), [BadThing(), "Final Note"],
              [Unprintable(), "Final Note"], "do not explode",
              b"not numbers", ("tuple", "notes"), ["a\nb", "c\r\nd", ""],
              None, ["ends with newline\n"]):
    e = ValueError(123)
    e.__notes__ = notes
    show("notes " + type(notes).__name__, e)
    nested = ExceptionGroup("g", [e])
    show("notes in a group, " + type(notes).__name__, nested)


class BrokenException(Exception):
    broken = False

    def __getattr__(self, name):
        if self.broken:
            raise ValueError(f"no {name}")
        raise AttributeError(name)


e = BrokenException(123)
show("notes lookup works", e)
e.broken = True
show("notes lookup raises", e)


# "Did you mean" (Python/suggestions.c): only an exception of exactly
# AttributeError, NameError or ImportError, the candidate closest by
# Levenshtein distance with case flips costing half a move, none past a
# third of the characters, none from 750 candidates or more, and names over
# 40 bytes never matched.  The suggestion is appended to the message line.
class Thing:
    blech = 1
    Spam = 2

    def __init__(self):
        self.inst_attr = 3


def attr_miss(obj, name):
    return caught(getattr, obj, name)


show("attribute, one edit", attr_miss(Thing(), "blich"))
show("attribute, case flip", attr_miss(Thing(), "spam"))
show("attribute, instance", attr_miss(Thing(), "inst_atr"))
show("attribute, nothing close", attr_miss(Thing(), "zzzzzzzz"))
show("attribute on a module", attr_miss(sys, "versio"))
show("attribute on an int", attr_miss(1, "rael"))
show("attribute set by hand, no obj", AttributeError("x", name="blich"))
show("attribute set by hand", AttributeError("x", name="blich", obj=Thing()))
show("attribute name not a str", AttributeError("x", name=42, obj=Thing()))


class Many:
    pass


for i in range(800):
    setattr(Many, "attr%d" % i, i)
show("750 candidates or more", attr_miss(Many(), "attr1x"))
long_name = "a" * 41
setattr(Thing, long_name, 1)
show("over 40 bytes", attr_miss(Thing(), long_name + "b"))
show("over 40, common prefix trims", attr_miss(Thing(), "a" * 40 + "b"))


class SubAttr(AttributeError):
    pass


show("an AttributeError subclass", SubAttr("x", name="blich", obj=Thing()))

blech_global = 1


def name_local():
    blech_local = 1  # noqa
    return blech_locl  # noqa


def name_global():
    return blech_globl  # noqa


def name_builtin():
    return lenn  # noqa


def name_stdlib():
    return math  # noqa


def name_stdlib_and_close():
    maths = 1  # noqa
    return math  # noqa


class WithSelf:
    def __init__(self):
        self.blech = 1

    def method(self):
        return blech  # noqa


def unbound():
    blech_local = blech_local + 1  # noqa


show("name, local", caught(name_local))
show("name, global", caught(name_global))
show("name, builtin", caught(name_builtin))
show("name, stdlib module", caught(name_stdlib))
show("name, stdlib module and a local", caught(name_stdlib_and_close))
show("name, self attribute", caught(WithSelf().method))
show("name, UnboundLocalError", caught(unbound))
show("name, no traceback", NameError("x", name="blech_globl"))


# A module of the test's own, so neither interpreter's path is printed.
fake_mod = types.ModuleType("fake_sugg_mod")
fake_mod.alpha_beta = 1
fake_mod.gamma = 2
sys.modules["fake_sugg_mod"] = fake_mod


def import_close():
    from fake_sugg_mod import alpha_bta  # noqa


def import_far():
    from fake_sugg_mod import zzzzzzzzzzz  # noqa


show("import, close", caught(import_close))
show("import, nothing close", caught(import_far))
show("import set by hand, module not loaded",
     ImportError("x", name="no_such_mod_xyz", name_from="foo"))
show("import set by hand", ImportError("x", name="fake_sugg_mod", name_from="gama"))


def non_str_global():
    globals()[1] = 2
    try:
        return caught(name_global)
    finally:
        del globals()[1]


show("a non-str key in globals", non_str_global())
