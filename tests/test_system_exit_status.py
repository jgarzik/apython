# Uncaught SystemExit inspects the exception's `code` attribute and accepts
# any int subclass (such as enum.IntEnum used by pytest) as the exit status.
import subprocess
import sys

CASES = [
    ("none_default", "import sys; sys.exit()"),
    ("none_explicit", "import sys; sys.exit(None)"),
    ("int_zero", "import sys; sys.exit(0)"),
    ("int_42", "import sys; sys.exit(42)"),
    ("bool_false", "import sys; sys.exit(False)"),
    ("bool_true", "import sys; sys.exit(True)"),
    ("intenum_zero", "import enum, sys\nclass E(enum.IntEnum):\n    OK = 0\nsys.exit(E.OK)"),
    ("intenum_nonzero", "import enum, sys\nclass E(enum.IntEnum):\n    ERR = 4\nsys.exit(E.ERR)"),
    ("int_subclass_zero", "import sys\nclass I(int): pass\nsys.exit(I(0))"),
    ("int_subclass_val", "import sys\nclass I(int): pass\nsys.exit(I(17))"),
    ("int_subclass_wide", "import sys\nclass I(int): pass\nsys.exit(I(1 << 100))"),
    ("i64_max", "import sys; sys.exit(2**63 - 1)"),
    ("i64_min", "import sys; sys.exit(-2**63)"),
    ("i64_overflow_pos", "import sys; sys.exit(2**63)"),
    ("i64_overflow_neg", "import sys; sys.exit(-2**63 - 1)"),
    ("bigint_overflow", "import sys; sys.exit(1 << 100)"),
    ("str_msg", "import sys; sys.exit('boom')"),
    ("multi_arg", "raise SystemExit(1, 2)"),
    ("mutated_code_int", "e = SystemExit(0); e.code = 7; raise e"),
    ("mutated_code_none", "e = SystemExit(5); e.code = None; raise e"),
    ("mutated_code_str", "e = SystemExit(0); e.code = 'msg'; raise e"),
    ("prop_code", "class SE(SystemExit):\n    @property\n    def code(self): return 9\nraise SE(0)"),
    ("prop_code_err", "class SE(SystemExit):\n    @property\n    def code(self): raise RuntimeError('bad')\n    def __str__(self): return 'fallback'\nraise SE(0)"),
    ("cls_attr_code", "class SE(SystemExit):\n    code = 11\nraise SE(0)"),
]

# CPython 3.12.3/3.12.12 exits 255 silently on C-long overflow, while 3.12.14+
# also writes OverflowError to stderr; compare returncode and stdout there.
OVERFLOW_CASES = {
    "int_subclass_wide",
    "i64_overflow_pos",
    "i64_overflow_neg",
    "bigint_overflow",
}

for name, code in CASES:
    r = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True)
    stderr = "" if name in OVERFLOW_CASES else r.stderr
    print(name, r.returncode, repr(r.stdout), repr(stderr))
