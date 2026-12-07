"""Regression tests for unicodedata.ucd_3_2_0.lookup, Unicode 15.0 Named
Sequences in unicodedata.lookup, and \\N{...} when sys.modules['unicodedata'] is None.
"""
import subprocess
import sys
import unicodedata


def test_ucd32_lookup_and_named_sequences():
    assert unicodedata.ucd_3_2_0.lookup("LATIN CAPITAL LETTER A") == "A"
    assert "\N{KANNADA LETTER LLLA}" == "\u0CDE"
    assert unicodedata.lookup("KANNADA LETTER LLLA") == "\u0CDE"
    for rejected in (
        "LATIN CAPITAL LETTER GHA",  # alias (not in 3.2.0)
        "TAMIL SYLLABLE SAI",        # named sequence (not in 3.2.0)
        "PILE OF POO",               # Unicode 6.0 (not in 3.2.0)
    ):
        try:
            unicodedata.ucd_3_2_0.lookup(rejected)
        except KeyError:
            pass
        else:
            raise AssertionError(f"ucd_3_2_0.lookup({rejected!r}) should raise KeyError")

    seqs = [
        ("LATIN SMALL LETTER R WITH TILDE", "\u0072\u0303"),
        ("TAMIL SYLLABLE SAI", "\u0BB8\u0BC8"),
        ("TAMIL SYLLABLE MOO", "\u0BAE\u0BCB"),
        ("TAMIL SYLLABLE NNOO", "\u0BA3\u0BCB"),
        ("TAMIL CONSONANT KSS", "\u0B95\u0BCD\u0BB7\u0BCD"),
    ]
    for name, expected in seqs:
        assert unicodedata.lookup(name) == expected, f"{name}: got {unicodedata.lookup(name)!r}"
        assert unicodedata.lookup(name.lower()) == expected
        try:
            eval(f"'\\N{{{name}}}'")
        except SyntaxError:
            pass
        else:
            raise AssertionError(f"\\N{{{name}}} should raise SyntaxError")


def test_named_escape_blocked_unicodedata():
    code = "import sys; sys.modules['unicodedata'] = None; eval(\"'\\\\N{SOFT HYPHEN}'\")"
    proc = subprocess.run(
        [sys.executable, "-c", code],
        capture_output=True,
        text=True,
    )
    assert proc.returncode != 0, "expected failure when sys.modules['unicodedata'] is None"
    assert "SyntaxError: (unicode error) \\N escapes not supported (can't load unicodedata module)" in proc.stderr, (
        f"unexpected stderr: {proc.stderr!r}"
    )


if __name__ == "__main__":
    for fn in (
        test_ucd32_lookup_and_named_sequences,
        test_named_escape_blocked_unicodedata,
    ):
        fn()
        print(f"PASS {fn.__name__}")
