# A bound builtin_method hides its docstring; the unbound descriptor
# and plain builtins keep theirs.
import re

print(re.compile("").match.__doc__)
print(re.Pattern.match.__doc__)
print(len.__doc__ is not None)
print("".upper.__doc__)
print(str.upper.__doc__)

# Only the class-taking Pattern methods hide their docstring when bound.
import re
p = re.compile("a")
for m in ("match", "fullmatch", "search", "sub", "subn", "finditer",
          "scanner", "findall", "split"):
    print(m, getattr(p, m).__doc__ is None)
