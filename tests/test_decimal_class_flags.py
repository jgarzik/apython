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

import inspect
print([n for n in dir(decimal.Context) if n in ("flags", "traps")])
print([n for n, _ in inspect.getmembers(decimal.Context)
       if n in ("flags", "traps")])
class Sub(decimal.Context):
    pass
try:
    super(Sub, Sub()).flags
except AttributeError:
    print("super AttributeError")
