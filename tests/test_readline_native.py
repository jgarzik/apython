"""Differential tests for native readline bindings."""

import os

try:
    import readline
except ImportError:
    # A build-tree oracle has no readline until its extension modules
    # are built; the probe adds build/lib.* to PYTHONPATH when it can.
    print("no readline")
    raise SystemExit(0)
import tempfile


def test_history():
    readline.clear_history()
    assert readline.get_current_history_length() == 0
    assert readline.get_history_item(0) is None
    assert readline.get_history_item(1) is None

    readline.add_history("alpha")
    readline.add_history("beta")
    assert readline.get_current_history_length() == 2
    assert readline.get_history_item(1) == "alpha"
    assert readline.get_history_item(2) == "beta"

    readline.replace_history_item(0, "ALPHA")
    assert readline.get_history_item(1) == "ALPHA"

    readline.remove_history_item(0)
    assert readline.get_current_history_length() == 1
    assert readline.get_history_item(1) == "beta"

    for bad in (-1, 999):
        try:
            readline.remove_history_item(bad)
            assert False
        except ValueError:
            pass
    print("history ok")


def test_history_file():
    readline.clear_history()
    readline.add_history("line 1")
    readline.add_history("line 2")
    readline.add_history("line 3")
    old_len = readline.get_history_length()
    with tempfile.NamedTemporaryFile(delete=False) as f:
        fname = f.name
    try:
        readline.set_history_length(2)
        assert readline.get_history_length() == 2
        readline.write_history_file(fname)
        readline.clear_history()
        readline.read_history_file(fname)
        assert readline.get_history_item(1) == "line 2"
        assert readline.get_history_item(2) == "line 3"
        readline.append_history_file(1, fname)
        readline.clear_history()
        readline.read_history_file(fname)
        assert readline.get_current_history_length() == 2
        assert readline.get_history_item(2) == "line 3"
    finally:
        readline.set_history_length(old_len)
        os.unlink(fname)
    print("history_file ok")


def test_completer_and_delims():
    old_delims = readline.get_completer_delims()
    try:
        readline.set_completer_delims(" \t")
        assert readline.get_completer_delims() == " \t"
    finally:
        readline.set_completer_delims(old_delims)

    def comp(text, state):
        return None

    assert readline.get_completer() is None
    readline.set_completer(comp)
    assert readline.get_completer() is comp
    readline.set_completer(None)
    assert readline.get_completer() is None
    assert isinstance(readline.get_begidx(), int)
    assert isinstance(readline.get_endidx(), int)
    assert isinstance(readline.get_completion_type(), int)
    assert isinstance(readline.get_line_buffer(), str)
    assert isinstance(readline._READLINE_VERSION, int)
    assert isinstance(readline._READLINE_LIBRARY_VERSION, str)
    print("completer_delims ok")


test_history()
test_history_file()
test_completer_and_delims()
