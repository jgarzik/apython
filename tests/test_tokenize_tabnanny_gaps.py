"""Regression tests for _tokenize tab/space inconsistency detection and
EOF-in-multi-line-statement TokenError (used by tabnanny & tokenize).
"""
import io
import tokenize


def test_inconsistent_tabs_and_spaces_indentation_error():
    src = 'if True:\n        print("hello")\n\tprint("world")\n'
    try:
        list(tokenize.generate_tokens(io.StringIO(src).readline))
    except TabError as e:
        assert e.msg == "inconsistent use of tabs and spaces in indentation", f"got {e.msg!r}"
        assert e.lineno == 3, f"got lineno={e.lineno}"
        assert e.text == '\tprint("world")', f"got text={e.text!r}"
    else:
        raise AssertionError("expected TabError for mixed tabs/spaces")


def test_eof_in_multiline_statement_token_error():
    src = "x = (\n    1 +\n    2\n"
    try:
        list(tokenize.generate_tokens(io.StringIO(src).readline))
    except tokenize.TokenError as e:
        assert "EOF in multi-line statement" in e.args[0], f"got {e.args!r}"
        assert isinstance(e.args[1], tuple) and e.args[1][1] == 0, f"got loc={e.args[1]!r}"
    else:
        raise AssertionError("expected TokenError for unclosed paren at EOF")


if __name__ == "__main__":
    test_inconsistent_tabs_and_spaces_indentation_error()
    print("PASS test_inconsistent_tabs_and_spaces_indentation_error")
    test_eof_in_multiline_statement_token_error()
    print("PASS test_eof_in_multiline_statement_token_error")
