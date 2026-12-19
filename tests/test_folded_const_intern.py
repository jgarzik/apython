# A string the compiler folds is interned on the same rule as a literal: when
# it looks like an identifier.  Two functions then share one object.
import sys

CASES = {
    "concat": ('"ab" + "cd"', '"abcd"'),
    "repeat": ('"ab" * 3', '"ababab"'),
    "subscript": ('"abcd"[1]', '"b"'),
    "empty": ('"ab" * 0', '""'),
    "nested": ('("x" + "y") + "z"', '"xyz"'),
}

for name, (folded, literal) in CASES.items():
    space = {}
    exec(f"def f(): return {folded}\ndef g(): return {literal}\n"
         f"def h(): return {folded}", space)
    f, g, h = space["f"], space["g"], space["h"]
    print(name, f() == g(), f() is g(), f() is h(),
          sys.intern(g()) is f())

space = {}
exec("def f(): return ('ab' + 'cd', 1)\ndef g(): return 'abcd'", space)
print("in a tuple", space["f"]()[0] is space["g"]())

# Not identifier-like: equal, but no promise of one object across modules.
a, b = {}, {}
exec("x = 'a ' + 'b'", a)
exec("x = 'a b'", b)
print("with a space", a["x"] == b["x"], a["x"] is b["x"])
