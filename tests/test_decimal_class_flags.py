# Context.flags and .traps are instance attributes only: the class
# access raises AttributeError, as in CPython.
import decimal

print(hasattr(decimal.Context, "flags"))
print(hasattr(decimal.Context, "traps"))
print(hasattr(decimal.Context, "prec"))
c = decimal.Context()
print(c.flags is not None)
print(c.traps is not None)
c.flags[decimal.Inexact] = True
print(c.flags[decimal.Inexact])
try:
    decimal.Context.flags
except AttributeError as e:
    print(type(e).__name__)
