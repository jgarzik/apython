# A bound builtin_method hides its docstring; the unbound descriptor
# and plain builtins keep theirs.
import re

print(re.compile("").match.__doc__)
print(re.Pattern.match.__doc__)
print(len.__doc__ is not None)
print("".upper.__doc__)
print(str.upper.__doc__)
