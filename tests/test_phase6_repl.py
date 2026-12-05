"""Differential tests for interactive console, compile flags, and print sinks."""

import code
import codeop
import io


def test_codeop_incomplete():
    for src in [
        "def f():\n    x = 1",
        "if True:",
        "if True:\n",
        "x = (1 +",
        'x = """abc',
        "x = 1 \\\n",
        "try:\n    pass\n",
        "match x:\n    case 1:\n        pass",
    ]:
        assert codeop.compile_command(src) is None, src

    for src in [
        "1 + 2",
        "def f():\n    x = 1\n",
        "def f():\n    x = 1\n\n",
        "if True: pass\n",
        "",
        "# comment only",
    ]:
        assert codeop.compile_command(src) is not None, src

    for src in [
        "def f():\n    print(0)\n    return yield 42",
        "1 + * 2",
    ]:
        try:
            codeop.compile_command(src)
            assert False, f"expected SyntaxError for {src!r}"
        except SyntaxError:
            pass
    print("codeop_incomplete ok")


def test_compile_lone_surrogate():
    for src, pos in [("\ud800", 0), ("x = '\udcff'", 5)]:
        try:
            compile(src, "<test>", "exec")
            assert False, f"expected UnicodeEncodeError for {src!r}"
        except UnicodeEncodeError as e:
            assert e.encoding == "utf-8"
            assert e.start == pos
            assert e.end == pos + 1
            assert e.reason == "surrogates not allowed"
    print("compile_surrogate ok")


def test_print_custom_sink():
    calls = []

    class Sink:
        def write(self, s):
            calls.append(s)

    sink = Sink()
    print("a", "b", "c", file=sink)
    print("x", "y", sep=",", end="!", file=sink)
    print(end="", file=sink)
    print(file=sink)
    print(calls)


def test_interactive_console():
    ns = {}
    out = io.StringIO()
    c = code.InteractiveConsole(ns)
    old_stdout = __import__("sys").stdout
    __import__("sys").stdout = out
    try:
        assert c.push("def add(a, b):") is True
        assert c.push("    return a + b") is True
        assert c.push("") is False
        assert c.push("add(20, 22)") is False
    finally:
        __import__("sys").stdout = old_stdout
    print(repr(out.getvalue()))


test_codeop_incomplete()
test_compile_lone_surrogate()
test_print_custom_sink()
test_interactive_console()
