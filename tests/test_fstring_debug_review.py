# Debug-text cuts from the 2026-12-28 review: a nested `=` field must
# not overwrite the outer field's cut decision, the last top-level `!`
# wins, string tokens are skipped whole, and a `#` after a backslash
# cuts.
import warnings
warnings.simplefilter("ignore", SyntaxWarning)
a, b, c, q = 1, 2, 3, "q"
print(repr(f'{f"{a=}"!="q"=:>6}'))
print(repr(f'{a!=b!=c=:>6}'))
print(repr(f"{f"{"!"}":>6}"))
print(repr(f"{f"{a:>3}{"x:y"}"=:>12}"))
print(repr(f'{""""q"""!=a=:>5}'))
print(repr(f"{'a\\#b'=}"))
print(repr(rf'{"\#"=}'))
