# Post-parse (symtab / codegen) SyntaxError location and source text tests:
# - Compiling from a non-file source (<string>) leaves SyntaxError.text as None
#   and reports 1-based UTF-8 byte offsets for non-ASCII lines.
# - Compiling from an existing file populates SyntaxError.text and matches
#   CPython's caret span on non-ASCII lines.
# - Parser SyntaxError still populates .text and code-point offsets.

import os
import subprocess
import sys
import tempfile

# 1. Post-parse error from <string>: text is None, UTF-8 byte offsets
for label, src in [
    ("str", 'return "ä"'),
    ("utf8_bytes", 'return "ä"'.encode("utf-8")),
    ("bom", b"\xef\xbb\xbf" + 'return "ä"'.encode("utf-8")),
    ("latin1", '# coding: latin1\nreturn "ä"'.encode("latin1")),
    ("prefixed", '"ä"; return "ä"'),
    ("break", 'break'),
]:
    try:
        compile(src, "<string>", "exec")
        assert False, label
    except SyntaxError as e:
        print("STR", label, e.msg, repr(e.text), e.lineno, e.offset, e.end_lineno, e.end_offset)

# 2. Parser error from <string>: text is set, code-point offsets
for label, src in [
    ("parse_nonascii", '"ä" + f(4, x for x in range(1))\n'),
    ("parse_eof", '1 + "ä" +\n'),
]:
    try:
        compile(src, "<string>", "exec")
        assert False, label
    except SyntaxError as e:
        print("PARSE", label, e.msg, repr(e.text), e.lineno, e.offset, e.end_lineno, e.end_offset)

# 3. Post-parse error from a real file: text is populated and caret width matches CPython
fd, path = tempfile.mkstemp(suffix=".py")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write('return "ä" #' + "ä" * 100 + "\n")
    proc = subprocess.run(
        [sys.executable, path],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    lines = proc.stderr.splitlines()
    print("FILE_RC", proc.returncode != 0)
    print("FILE_LINE", lines[-3][:40])
    print("FILE_CARET", lines[-2])
    print("FILE_MSG", lines[-1])
finally:
    os.unlink(path)
